import Foundation
import SwiftData
import os
import Network
import Observation

// MARK: - Fortschritt (MainActor)

/// Fortschritt des laufenden Offline-Laufs, direkt beobachtbar aus SwiftUI.
@MainActor
@Observable
final class OfflineSyncProgress {
    static let shared = OfflineSyncProgress()
    private init() {}

    /// Läuft gerade ein Durchgang?
    var isActive: Bool = false
    /// Name des Albums, das gerade an der Reihe ist.
    var currentPinName: String = ""
    /// Dateien, die dieser Durchgang insgesamt zu laden hat (über alle Alben).
    var total: Int = 0
    /// Bereits geladene Dateien in diesem Durchgang.
    var completed: Int = 0
    /// Dateien, die in diesem Durchgang fehlgeschlagen sind.
    var failed: Int = 0
    /// Der Nutzer hat Abbrechen gedrückt, der Lauf ebbt gerade aus.
    var isCancelling: Bool = false
    /// Laufende Anfragen (`assetId` → Beginn) — für die Live-Anzeige im Download-Log:
    /// Steht der Zähler, zeigt das Alter der ältesten Anfrage, ob sie hängen.
    var anfragen: [String: Date] = [:]
    /// Wann zuletzt eine Datei fertig wurde (oder das Laden begann).
    var letzteDatei: Date?
    /// Vermerke (`pinId`), deren Lauf vor einer Datei anhielt, weil das Netz teuer ist
    /// und das Album nicht über Mobilfunk laden darf. **Nicht** Teil von `reset()`:
    /// Der Zustand muss den Lauf überdauern, sonst sähe die Ansicht ihn nie.
    var wartetAufWLAN: Set<String> = []
    /// Vermerke, die der Nutzer freigegeben hat, während ein Lauf sie womöglich
    /// noch in der Arbeitsliste trägt. Auf dem MainActor gesetzt — in derselben
    /// Bewegung wie das Entfernen der WLAN-Marke —, damit ein nachzügelnder
    /// `vermerkeWartend(…, true)` des Laufs die Marke nicht wieder setzt.
    /// Ein erneutes Pinnen nimmt den Eintrag heraus.
    var freigegeben: Set<String> = []

    var progress: Double {
        guard total > 0 else { return 0 }
        return Double(completed) / Double(total)
    }

    var labelText: String {
        guard isActive else { return "" }
        if isCancelling { return String(localized: "Cancelling…") }
        guard total > 0 else { return String(localized: "Preparing…") }
        var text = String(localized: "\(completed)/\(total) files")
        if !currentPinName.isEmpty { text += " · \(currentPinName)" }
        if failed > 0 { text += " · " + String(localized: "\(failed) failed") }
        return text
    }

    /// Bricht den laufenden Durchgang ab. Bereits geladene Dateien bleiben liegen.
    func cancel() {
        guard isActive, !isCancelling else { return }
        isCancelling = true
        Task { await OfflineDownloadManager.shared.cancel(grund: "Nutzer") }
    }

    /// Der Nutzer hat den Vermerk aufgehoben: WLAN-Marke weg und gesperrt, bis er
    /// wieder gepinnt wird.
    func markiereFreigegeben(_ pinId: String) {
        freigegeben.insert(pinId)
        wartetAufWLAN.remove(pinId)
    }

    func markiereGepinnt(_ pinId: String) {
        freigegeben.remove(pinId)
    }

    fileprivate func reset() {
        anfragen = [:]
        letzteDatei = nil
        isActive = false
        isCancelling = false
        currentPinName = ""
        total = 0
        completed = 0
        failed = 0
    }
}

// MARK: - Auflösung von Smart Alben

/// Löst die Mitgliedschaft gepinnter Smart Alben auf.
///
/// Eigener Typ auf dem MainActor, weil ``SmartAlbumMirrorService`` dort lebt und
/// SwiftData-Objekte ihren Context nicht verlassen dürfen: Der ``OfflineDownloadManager``
/// darf seine `SmartAlbum`-Instanzen nicht herüberreichen. Also läuft die Auflösung
/// vollständig hier — mit eigenem Context — und zurück gehen nur Zeichenketten.
@MainActor
enum OfflineSmartAlbumResolver {

    /// - Parameter smartAlbumIds: `SmartAlbum.id.uuidString` der gepinnten Smart Alben.
    /// - Returns: Ergebnis je `uuidString`. Fehlt ein Eintrag, gibt es das Album nicht mehr.
    static func resolve(
        smartAlbumIds: [String],
        container: ModelContainer,
        apiClient: ImmichAPIClient
    ) async -> [String: SmartAlbumResolution] {
        guard !smartAlbumIds.isEmpty else { return [:] }

        let context = ModelContext(container)
        let wanted = Set(smartAlbumIds)
        let albums = ((try? context.fetch(FetchDescriptor<SmartAlbum>())) ?? [])
            .filter { wanted.contains($0.id.uuidString) }
        guard !albums.isEmpty else { return [:] }

        // Der vollständige Bestand — nur so gilt `poolIsComplete`. Das Laden ist
        // SQLite-Arbeit und gehört nicht auf den MainActor.
        let pool = await Task.detached(priority: .utility) {
            GridIndexStore.shared.loadAll()
        }.value

        guard !pool.isEmpty else {
            let reason = "Der lokale Bildbestand ist noch leer — die Regeln lassen sich nicht auswerten."
            return albums.reduce(into: [:]) { $0[$1.id.uuidString] = .skipped(reason: reason) }
        }

        let service = SmartAlbumMirrorService(apiClient: apiClient)
        // Aus dem eigenen Context, nicht aus `albums`: Das sind nur die gepinnten
        // Smart Alben, ausgenommen gehören aber die Spiegel *aller*.
        let mirroredAlbumIds = SmartAlbum.mirroredServerAlbumIds(in: context)
        var results: [String: SmartAlbumResolution] = [:]
        for album in albums {
            results[album.id.uuidString] = await service.resolveTargetIds(
                for: album,
                basePool: pool,
                poolIsComplete: true,
                mirroredAlbumIds: mirroredAlbumIds
            )
        }
        return results
    }
}

/// Eine zu ladende Datei: welches Asset, in welchen Monatsordner, welche Fassung.
struct OfflineLadeposten: Equatable, Sendable {
    let assetId: String
    let monthKey: String
    let fassung: OfflineFassung
}

// MARK: - Download-Manager

/// Hält die Originale der offline gepinnten Alben und Smart Alben auf der Platte.
actor OfflineDownloadManager {
    static let shared = OfflineDownloadManager()

    /// Mindest-Pause zwischen automatischen Offline-Läufen (15 Minuten).
    /// Wird in UserDefaults persistiert — überlebt App-Neustarts.
    private static let cooldownInterval: TimeInterval = 15 * 60
    private static let lastSyncKey = "offlineSync.lastSyncDate"

    /// Wie viele Dateien gleichzeitig geladen werden. Sechs ist der Kompromiss zwischen
    /// Durchsatz auf Strecken mit hoher Latenz (z. B. VPN/Tailscale mit ~300 ms RTT) und
    /// Serverlast.
    static let maxConcurrentDownloads = 6
    /// Nach so vielen fertigen Dateien wird zwischengespeichert. Nicht nach jeder Datei
    /// (zu viele Schreibvorgänge) und nicht erst am Ende (ein Absturz verlöre alles).
    private static let persistBatchSize = 5

    private let monitor = NWPathMonitor()
    private var isMetered: Bool = false
    private var isSyncing: Bool = false
    private var cancelRequested: Bool = false

    /// Ein Auftrag, der während eines laufenden Durchgangs kam. Wird nicht
    /// verworfen, sondern am Laufende nachgeschoben — auf dem Telefon starten nur
    /// Pinnen und der Knopf im Albumdetail Läufe, ein verworfener Auftrag käme
    /// dort nie wieder.
    private struct Auftrag {
        var container: ModelContainer
        var apiClient: ImmichAPIClient
        var respectMetered: Bool
        var force: Bool
        var mobilfunkFreigabe: Set<String>
        var ausloeser: String

        mutating func vereinige(mit neu: Auftrag) {
            if neu.ausloeser != ausloeser { ausloeser += " + " + neu.ausloeser }
            container = neu.container
            apiClient = neu.apiClient
            respectMetered = respectMetered && neu.respectMetered
            force = force || neu.force
            mobilfunkFreigabe.formUnion(neu.mobilfunkFreigabe)
        }
    }
    private var vorgemerkt: Auftrag?
    /// Wer auf das Ende der ganzen Kette (inkl. nachgeschobener Läufe) wartet.
    private var endeWartende: [CheckedContinuation<Void, Never>] = []
    /// Während des Laufs freigegebene Vermerke (`pinId`) — vor jeder Datei geprüft.
    private var verworfenePins: Set<String> = []

    /// Container und Client für Läufe, die das Telefon selbst anstößt (Netzwechsel,
    /// Vordergrund). Setzt nur ``nachholen(container:apiClient:)`` — der Mac nie.
    private var nachholKontext: (container: ModelContainer, apiClient: ImmichAPIClient)?
    /// `isMetered` ist bis zum ersten Pfad-Rückruf nur ein Vorgabewert (`false`).
    private var pfadBekannt = false
    /// Führt der Pfad wirklich ins Netz? Siehe ``ConnectionManager/netzNutzbar(_:)``.
    private var netzNutzbar = true
    private var nachholenNachPfad = false

    private var lastSyncDate: Date? {
        get { AppEnvironment.defaults.object(forKey: Self.lastSyncKey) as? Date }
        set { AppEnvironment.defaults.set(newValue, forKey: Self.lastSyncKey) }
    }

    /// Welche Offline-Wahl ein Vermerk hat. Setzt nur der iOS-Client; ohne Quelle
    /// verhält sich der Lader exakt wie vor der Offline-Qualität (Mac).
    private var wahlQuelle: (@Sendable (String) -> OfflineWahl?)?

    func setzeWahlQuelle(_ quelle: @escaping @Sendable (String) -> OfflineWahl?) {
        wahlQuelle = quelle
    }

    typealias ReihenfolgeEintrag = (pinId: String, kind: OfflinePinKind, pinnedAt: Date)

    /// In welcher Reihenfolge die Vermerke aufgelöst und geladen werden (iOS:
    /// ``OfflineReihenfolge``). Bekommt Werte statt `OfflinePin`s, weil die nicht
    /// `Sendable` sind; liefert `pinId`s. Ohne Quelle (Mac) bleibt es bei `pinnedAt`.
    private var reihenfolgeQuelle: (@Sendable ([ReihenfolgeEintrag]) -> [String])?

    func setzeReihenfolgeQuelle(_ quelle: @escaping @Sendable ([ReihenfolgeEintrag]) -> [String]) {
        reihenfolgeQuelle = quelle
    }

    /// `pins` in der Reihenfolge der Quelle; was sie nicht nennt, hängt hinten an.
    private func geordnet(_ pins: [OfflinePin]) -> [OfflinePin] {
        guard let reihenfolgeQuelle else { return pins }
        let ids = reihenfolgeQuelle(pins.map { ($0.pinId, $0.kind, $0.pinnedAt) })
        let rang = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return pins.enumerated()
            .sorted { (rang[$0.element.pinId] ?? Int.max, $0.offset) < (rang[$1.element.pinId] ?? Int.max, $1.offset) }
            .map(\.element)
    }

    /// - Parameter ueberwacheNetz: `false` nur in Tests, die die Netzlage selbst setzen.
    init(ueberwacheNetz: Bool = true) {
        guard ueberwacheNetz else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            let beschreibung = Self.pfadBeschreibung(path)
            let nutzbar = ConnectionManager.netzNutzbar(path)
            Task { [weak self] in
                await self?.updateMeteredStatus(path.isExpensive || path.isConstrained, pfad: beschreibung,
                                                netzNutzbar: nutzbar)
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .background))
    }

    func updateMeteredStatus(_ metered: Bool, pfad: String? = nil, netzNutzbar: Bool = true) {
        self.netzNutzbar = netzNutzbar
        if let pfad {
            if pfad != pfadText, isSyncing { netzWechsel += 1 }
            pfadText = pfad
        }
        let warTeuer = isMetered
        let ersterRueckruf = !pfadBekannt
        self.isMetered = metered
        pfadBekannt = true
        // Wieder günstiges Netz (oder erstmals bekannt, nachdem ein Nachholen
        // darauf wartete): Wartendes weiterladen.
        if !metered && (warTeuer || (ersterRueckruf && nachholenNachPfad)) {
            nachholenNachPfad = false
            pruefeNachholen(ausloeser: nachholAusloeser == "Vordergrund" ? "Netzwechsel" : nachholAusloeser)
        }
    }

    /// Einstieg für das Telefon: beim Start und bei jeder Rückkehr in den
    /// Vordergrund. Merkt sich Container und Client für spätere Netzwechsel und
    /// startet einen Lauf — erzwungen, wenn etwas unvollständig ist (wartet auf
    /// WLAN, nie fertig geworden, nach der letzten Auflösung nicht fertig —
    /// etwa weil die App mitten im Laden beendet wurde), sonst mit Cooldown.
    /// Vor dem ersten Pfad-Rückruf wird nur vorgemerkt: `isMetered` wäre bis
    /// dahin geraten.
    func nachholen(container: ModelContainer, apiClient: ImmichAPIClient, ausloeser: String = "Vordergrund") {
        nachholKontext = (container, apiClient)
        nachholAusloeser = ausloeser
        guard pfadBekannt else {
            nachholenNachPfad = true
            return
        }
        pruefeNachholen(ausloeser: ausloeser)
    }

    private func pruefeNachholen(ausloeser: String) {
        // Ohne WLAN, Mobilfunk oder Kabel (Flugmodus, auch mit VPN-Tunnel) hinge der
        // Lauf nur in den Fristen und stünde auf „Vorbereitung…“ (Gerätebefund
        // 26.10.2026). Kommt das Netz zurück, verbindet der `ConnectionManager` neu,
        // und das Telefon ruft mit dem neuen Client wieder `nachholen` auf.
        guard netzNutzbar, let kontext = nachholKontext else { return }
        Task {
            let wartet = await MainActor.run { !OfflineSyncProgress.shared.wartetAufWLAN.isEmpty }
            let unvollstaendig = wartet || Self.hatUnvollstaendigeVermerke(in: ModelContext(kontext.container))
            await self.syncOfflineAlbums(container: kontext.container, apiClient: kontext.apiClient,
                                         force: unvollstaendig, ausloeser: ausloeser)
        }
    }

    /// Ein Vermerk, dessen letzte Auflösung nach dem letzten vollständigen Lauf
    /// liegt (oder der nie fertig wurde), hat noch Arbeit.
    static func hatUnvollstaendigeVermerke(in context: ModelContext) -> Bool {
        OfflinePinStore.allPins(in: context).contains { pin in
            guard let fertig = pin.lastCompletedAt else { return true }
            if let aufgeloest = pin.lastResolvedAt, aufgeloest > fertig { return true }
            return false
        }
    }

    /// Bricht den laufenden Durchgang ab. Wirkt wie `Task.isCancelled`, überlebt aber die
    /// `Task.detached`-Grenzen, über die der Lauf aus dem Sync heraus gestartet wird.
    func cancel(grund: String = "Abbruch") {
        guard isSyncing else { return }
        if abbruchGrund == nil { abbruchGrund = grund }
        cancelRequested = true
        vorgemerkt = nil
        AppLogger.cache.info("OfflineDownloadManager: Abbruch angefordert")
    }

    /// Läuft gerade ein Durchgang (oder ein nachgeschobener)?
    var laeuft: Bool { isSyncing }

    /// Kehrt zurück, sobald kein Lauf mehr läuft — auch kein nachgeschobener.
    /// Sofort, wenn gerade nichts läuft.
    func warteAufEnde() async {
        guard isSyncing else { return }
        await withCheckedContinuation { endeWartende.append($0) }
    }

    /// Bricht ab und wartet, bis der Lauf wirklich steht. Für alles, was danach
    /// Store oder Offline-Ablage leert (Abmelden, Kontowechsel): Ein noch
    /// laufender Download schriebe sonst in den geleerten Bestand.
    func abbrechenUndWarten() async {
        cancel(grund: "Abmelden/Kontowechsel")
        await warteAufEnde()
    }

    /// Der Vermerk wurde aufgehoben: Der laufende Durchgang lädt für ihn keine
    /// Datei mehr und schreibt nichts mehr an ihn.
    func verwirf(pinId: String) {
        guard isSyncing else { return }
        verworfenePins.insert(pinId)
    }

    private var shouldStop: Bool {
        cancelRequested || Task.isCancelled
    }

    // MARK: - Hauptlauf

    /// Löst alle Offline-Vermerke auf und lädt fehlende Originale nach.
    /// - Parameter force: Ignoriert den 15-Minuten-Cooldown (manuell ausgelöst).
    /// - Parameter mobilfunkFreigabe: Vermerke (`pinId`), die in **diesem** Lauf auch
    ///   über eine teure Verbindung laden dürfen („Jetzt laden“ im Albumdetail). Gilt
    ///   nur mit Wahl-Quelle; alle anderen Vermerke behalten ihre eigene Wahl.
    func syncOfflineAlbums(
        container: ModelContainer,
        apiClient: ImmichAPIClient,
        respectMetered: Bool = true,
        force: Bool = false,
        mobilfunkFreigabe: Set<String> = [],
        ausloeser: String = "Sync"
    ) async {
        let auftrag = Auftrag(container: container, apiClient: apiClient, respectMetered: respectMetered,
                              force: force, mobilfunkFreigabe: mobilfunkFreigabe, ausloeser: ausloeser)
        if isSyncing {
            // Vormerken statt verwerfen; Freigaben und `force` vereinigen sich.
            if vorgemerkt == nil { vorgemerkt = auftrag } else { vorgemerkt?.vereinige(mit: auftrag) }
            return
        }

        isSyncing = true
        var naechster: Auftrag? = auftrag
        while let jetzt = naechster {
            cancelRequested = false
            abbruchGrund = nil
            verworfenePins = []
            await einLauf(container: jetzt.container, apiClient: jetzt.apiClient,
                          respectMetered: jetzt.respectMetered, force: jetzt.force,
                          mobilfunkFreigabe: jetzt.mobilfunkFreigabe, ausloeser: jetzt.ausloeser)
            // Direkt abwarten statt über ein losgelassenes `Task`: sonst träfe das
            // Zurücksetzen womöglich erst im nachgeschobenen Lauf ein.
            await updateProgress { $0.reset() }
            naechster = vorgemerkt
            vorgemerkt = nil
        }
        isSyncing = false
        cancelRequested = false
        verworfenePins = []
        let wartende = endeWartende
        endeWartende = []
        for w in wartende { w.resume() }
    }

    private func einLauf(
        container: ModelContainer,
        apiClient: ImmichAPIClient,
        respectMetered: Bool,
        force: Bool,
        mobilfunkFreigabe: Set<String>,
        ausloeser: String
    ) async {
        var eintrag = OfflineLaufEintrag(start: Date())
        eintrag.netzTeuerBeiStart = isMetered
        eintrag.erzwungen = force
        eintrag.ausloeser = ausloeser
        eintrag.netzStart = pfadText
        eintrag.geraet = OfflineGeraeteZustand.text()
        letzterDownloadFehler = nil
        sammler = OfflineMessSammler()
        netzWechsel = 0
        aufloesungsZeiten = [:]
        ladenBeginn = nil
        let beginnt = await einLaufKern(container: container, apiClient: apiClient,
                                        respectMetered: respectMetered, force: force,
                                        mobilfunkFreigabe: mobilfunkFreigabe, eintrag: &eintrag)
        // Ein Lauf, den der Cooldown abwies, wäre nur Rauschen im Protokoll.
        guard beginnt else { return }
        eintrag.ersterFehler = letzterDownloadFehler
        OfflineLaufProtokoll().haengeAn(eintrag)
    }

    /// Der Fehlertext der ersten fehlgeschlagenen Datei des laufenden Durchgangs.
    private var letzterDownloadFehler: String?

    // Messung für das Lauf-Protokoll (siehe ``OfflineLaufProtokoll``).
    private var sammler = OfflineMessSammler()
    private var ladenBeginn: Date?
    private var netzWechsel = 0
    /// Beschreibung des aktuellen Netzpfads („WLAN“, „Mobilfunk, teuer“ …).
    private var pfadText = "?"
    private var aufloesungsZeiten: [String: Double] = [:]
    private var abbruchGrund: String?
    private var nachholAusloeser = "Vordergrund"

    private func nimmMessung(_ messung: OfflineDateiMessung) {
        let minute = ladenBeginn.map { Int(Date().timeIntervalSince($0) / 60) } ?? 0
        sammler.nimm(messung, minute: minute)
    }

    /// Hängt die Messwerte einer Datei über Wiederholungen hinweg zusammen.
    private final class DateiBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _versuche = 0
        private var _metrik: OfflineTransferMetrik?
        func neuerVersuch() { lock.lock(); _versuche += 1; _metrik = nil; lock.unlock() }
        func setze(_ m: OfflineTransferMetrik) { lock.lock(); _metrik = m; lock.unlock() }
        var versuche: Int { lock.lock(); defer { lock.unlock() }; return max(1, _versuche) }
        var metrik: OfflineTransferMetrik? { lock.lock(); defer { lock.unlock() }; return _metrik }
    }

    static func pfadBeschreibung(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "kein Netz" }
        var art = "sonstiges"
        if path.usesInterfaceType(.wifi) { art = "WLAN" }
        else if path.usesInterfaceType(.cellular) { art = "Mobilfunk" }
        else if path.usesInterfaceType(.wiredEthernet) { art = "Kabel" }
        var flags: [String] = []
        if path.isExpensive { flags.append("teuer") }
        if path.isConstrained { flags.append("eingeschränkt") }
        return flags.isEmpty ? art : art + " (" + flags.joined(separator: ", ") + ")"
    }

    private func merkeDownloadFehler(_ fehler: Error) {
        guard letzterDownloadFehler == nil else { return }
        // `localizedDescription` verschluckt bei vielen Fehlern das Entscheidende
        // (siehe `ThumbnailFehlerDrossel`); die Roh-Beschreibung ist länger, aber ehrlich.
        let roh = (fehler as? URLError).map { "URLError \($0.code.rawValue)" } ?? "\(fehler)"
        letzterDownloadFehler = String(roh.prefix(120))
    }

    /// - Returns: `false`, wenn der Cooldown den Lauf abwies, bevor er begann.
    private func einLaufKern(
        container: ModelContainer,
        apiClient: ImmichAPIClient,
        respectMetered: Bool,
        force: Bool,
        mobilfunkFreigabe: Set<String>,
        eintrag: inout OfflineLaufEintrag
    ) async -> Bool {
        if !force, let last = lastSyncDate,
           Date().timeIntervalSince(last) < Self.cooldownInterval {
            return false
        }

        // Mit Wahl-Quelle entscheidet jedes Album selbst (Mobilfunk-Freigabe),
        // geprüft vor jeder Datei. Ohne Quelle (Mac) wie bisher: gar nicht erst anfangen.
        if respectMetered && isMetered && wahlQuelle == nil {
            AppLogger.cache.info("OfflineDownloadManager: Lauf übersprungen — getaktete Verbindung.")
            eintrag.ende = .uebersprungenNetz
            return true
        }

        // `isActive` **hier**, nicht erst wenn die Dateiliste steht. Zwischen
        // diesen beiden Punkten löst der Lauf die Albumzugehörigkeit über die
        // API auf — bei einem Album mit vielen Assets sind das mehrere Sekunden
        // Netzverkehr. Solange `isActive` dabei `false` blieb, hielten die
        // Ansichten den Lauf für gar nicht gestartet: Auf dem Telefon stand
        // deshalb „Wartet auf WLAN oder auf den nächsten Durchgang", während
        // der Download in Wahrheit längst lief.
        //
        // `labelText` war für diese Phase schon vorbereitet: Bei `total == 0`
        // sagt es „Vorbereitung…". Diese Zeile ist also weniger eine Änderung
        // als das Nachholen dessen, was die Anzeige immer schon annahm.
        // `syncOfflineAlbums` setzt nach jedem Lauf alles zurück, auch nach den
        // frühen Rückwegen.
        await updateProgress { p in
            p.isActive = true
            p.total = 0
            p.completed = 0
            p.failed = 0
        }

        let bgContext = ModelContext(container)
        bgContext.autosaveEnabled = false

        // Alt-Markierungen an Alben übernehmen — einmalig, danach ein No-Op.
        OfflinePinStore.migrateLegacyFlags(in: bgContext)

        let pins = geordnet(OfflinePinStore.allPins(in: bgContext))
        guard !pins.isEmpty else {
            // Ohne Vermerk bleibt das Cooldown-Fenster absichtlich unverbraucht: Sonst
            // blockierte ein Leerlauf genau den Lauf, der nach dem Pinnen etwas zu tun hätte.
            eintrag.ende = .keinVermerk
            return true
        }
        let aufloesungBeginn = Date()

        AppLogger.cache.info("OfflineDownloadManager: Lauf für \(pins.count) Vermerk(e) gestartet.")
        lastSyncDate = Date()

        // ── 1. Mitgliedschaft auflösen ────────────────────────────────────────
        let smartIds = pins.filter { $0.kind == .smartAlbum }.map(\.targetId)
        let smartResolutions = await OfflineSmartAlbumResolver.resolve(
            smartAlbumIds: smartIds,
            container: container,
            apiClient: apiClient
        )

        var verschwunden = Set<String>()
        var personenAufServer: Set<String>?
        for pin in pins {
            guard !shouldStop else { break }
            let pinBeginn = Date()
            defer { aufloesungsZeiten[pin.pinId] = Date().timeIntervalSince(pinBeginn) }
            switch pin.kind {
            case .album:
                if await resolveAlbumPin(pin, apiClient: apiClient, bgContext: bgContext) == .gibtEsNichtMehr {
                    verschwunden.insert(pin.pinId)
                }
            case .smartAlbum:
                applySmartResolution(smartResolutions[pin.targetId], to: pin)
            case .zuletzt:
                await resolveZuletztPin(pin, apiClient: apiClient, bgContext: bgContext)
            case .favoriten, .person:
                if pin.kind == .person, personenAufServer == nil {
                    // Einmal je Lauf. Schlägt das fehl, gilt niemand als weg.
                    personenAufServer = (try? await apiClient.getPeople(withHidden: true)).map { Set($0.map(\.id)) }
                }
                if pin.kind == .person, let personenAufServer, !personenAufServer.contains(pin.targetId) {
                    pin.lastError = Self.personWegText
                    verschwunden.insert(pin.pinId)
                    continue
                }
                guard let filter = OfflineQuellenFilter.filter(kind: pin.kind, targetId: pin.targetId) else { continue }
                await resolveSuchPin(pin, filter: filter, apiClient: apiClient, bgContext: bgContext)
            }
        }
        try? bgContext.save()
        eintrag.aufloesungSek = Date().timeIntervalSince(aufloesungBeginn)

        // ── 2. Arbeitsliste bilden ────────────────────────────────────────────
        // Als einfache Werte, nicht als SwiftData-Objekte: nur so lassen sich die
        // Downloads gefahrlos parallelisieren.
        var work: [(pin: OfflinePin, items: [OfflineLadeposten], mobilfunk: Bool)] = []
        for pin in pins where !verschwunden.contains(pin.pinId) {
            let wahl = wahlQuelle?(pin.pinId)
            let items: [OfflineLadeposten]
            if let wahl {
                items = Self.fehlendeDateien(for: pin.assetIds, in: bgContext, wahl: wahl)
            } else {
                items = missingDownloads(for: pin.assetIds, in: bgContext)
                    .map { OfflineLadeposten(assetId: $0.assetId, monthKey: $0.monthKey, fassung: .original) }
            }
            if items.isEmpty {
                await vermerkeWartend(pin.pinId, false)
                // Nichts zu tun heißt fertig — auch wenn ein anderer Vermerk noch
                // lädt oder auf WLAN wartet (sonst bliebe ein reines Videoalbum mit
                // „Videos: Keine“ ewig auf „wird geladen“). Nur mit Wahl: der Mac
                // bleibt, wie er war.
                if wahl != nil, pin.lastError == nil { pin.lastCompletedAt = Date() }
            } else {
                work.append((pin, items, wahl?.mobilfunk ?? false))
            }
        }
        // Dasselbe Foto in zwei Quellen (Favorit *und* bei Mia) stünde sonst in
        // beiden Listen und würde zweimal geladen. Nur mit Wahl — der Mac bleibt.
        // Was dabei wegfällt, hält der Nachlauf unten nach: Ob die andere Quelle das
        // Foto wirklich geladen hat, weiß erst die Platte.
        var nachzupruefen: [(pin: OfflinePin, mobilfunk: Bool)] = []
        if wahlQuelle != nil {
            let bereinigt = Self.entdoppelt(work.map { ($0.items, $0.mobilfunk) })
            var behalten: [(pin: OfflinePin, items: [OfflineLadeposten], mobilfunk: Bool)] = []
            for (eintrag, items) in zip(work, bereinigt) {
                if items.count < eintrag.items.count { nachzupruefen.append((eintrag.pin, eintrag.mobilfunk)) }
                if !items.isEmpty { behalten.append((eintrag.pin, items, eintrag.mobilfunk)) }
            }
            work = behalten
        }
        // Die eben fertig gewordenen Vermerke sichern — ein Lauf, dessen übrige
        // Vermerke nur auf WLAN warten, erreicht sonst kein `save()` mehr.
        try? bgContext.save()

        eintrag.quellen = work.map {
            "\($0.pin.displayName): \($0.items.count) Dateien (Auflösung \(OfflineLaufEintrag.sek(aufloesungsZeiten[$0.pin.pinId] ?? 0)))"
        }
        let jeFassung = Dictionary(grouping: work.flatMap(\.items), by: { $0.fassung.rawValue }).mapValues(\.count)
        eintrag.fassungen = OfflineLaufEintrag.zaehlung(jeFassung)

        let overallTotal = work.reduce(0) { $0 + $1.items.count }
        guard overallTotal > 0 else {
            for pin in pins where pin.lastError == nil && !verworfenePins.contains(pin.pinId) {
                pin.lastCompletedAt = Date()
            }
            try? bgContext.save()
            AppLogger.cache.debug("OfflineDownloadManager: alles vollständig, nichts zu laden.")
            await evictNoLongerPinned(container: container)
            eintrag.ende = .nichtsZuTun
            return true
        }
        eintrag.geplant = overallTotal
        let ladeStart = Date()
        ladenBeginn = ladeStart
        await updateProgress { $0.letzteDatei = ladeStart }
        var netzGestoppt = false

        // `isActive` steht schon seit dem Beginn des Laufs; hier kommt nur die
        // nun bekannte Gesamtzahl dazu, womit `labelText` von „Vorbereitung…"
        // auf „0/N Dateien" wechselt.
        await updateProgress { p in
            p.total = overallTotal
            p.completed = 0
            p.failed = 0
        }

        // ── 3. Laden ──────────────────────────────────────────────────────────
        var erreicht = 0
        for entry in work {
            guard !shouldStop else { break }
            erreicht += 1
            // Während des Laufs freigegeben? Dann weder laden noch an den
            // (gelöschten) Vermerk schreiben.
            guard !verworfenePins.contains(entry.pin.pinId),
                  Self.pinExistiert(entry.pin.pinId, in: container) else {
                verworfenePins.insert(entry.pin.pinId)
                continue
            }
            let netzPruefen = respectMetered && !entry.mobilfunk
                && !mobilfunkFreigabe.contains(entry.pin.pinId)
            if netzPruefen && isMetered {
                // Mac: wie bisher der ganze Lauf. iOS: nur dieses Album wartet,
                // ein anderes darf vielleicht über Mobilfunk.
                guard wahlQuelle != nil else { break }
                await vermerkeWartend(entry.pin.pinId, true)
                netzGestoppt = true
                continue
            }

            let pinName = entry.pin.displayName
            await updateProgress { $0.currentPinName = pinName }
            AppLogger.cache.info("OfflineDownloadManager: \(entry.items.count) Datei(en) fehlen für '\(pinName)'.")

            let ergebnis = await download(
                items: entry.items,
                apiClient: apiClient,
                bgContext: bgContext,
                // Vor **jeder** Datei nur mit Wahl-Quelle — der Mac prüft wie bisher
                // nur zwischen Vermerken.
                netzPruefen: netzPruefen && wahlQuelle != nil,
                pinId: entry.pin.pinId
            )

            guard !verworfenePins.contains(entry.pin.pinId) else { continue }
            if ergebnis.angehalten { netzGestoppt = true }
            await vermerkeWartend(entry.pin.pinId, ergebnis.angehalten)
            if ergebnis.fehler > 0 {
                entry.pin.lastError = Self.downloadFehlerText(fehler: ergebnis.fehler, von: entry.items.count)
            } else if ergebnis.abgebrochen {
                // Abbruch ist kein Fehler, aber auch nicht fertig.
            } else if !ergebnis.angehalten {
                entry.pin.lastError = nil
                entry.pin.lastCompletedAt = Date()
            }
            try? bgContext.save()
        }

        // Abgebrochen: Was nicht mehr erreicht wurde, wartet auch nicht mehr auf
        // WLAN — es läuft ja nichts mehr, das weitermachen könnte.
        for entry in work.dropFirst(erreicht) {
            await vermerkeWartend(entry.pin.pinId, false)
        }

        // ── 4. Nachlauf der Entdoppelten ──────────────────────────────────────
        // Eine Quelle, der das Entdoppeln Posten abgenommen hat, ist erst fertig,
        // wenn deren Dateien auch liegen. Die andere Quelle kann gescheitert sein,
        // auf WLAN warten oder mitten im Lauf freigegeben worden sein.
        for (pin, mobilfunk) in nachzupruefen where !shouldStop {
            guard !verworfenePins.contains(pin.pinId), Self.pinExistiert(pin.pinId, in: container),
                  let wahl = wahlQuelle?(pin.pinId) else { continue }
            let rest = Self.fehlendeDateien(for: pin.assetIds, in: bgContext, wahl: wahl)
            guard !rest.isEmpty else {
                if pin.lastError == nil { pin.lastCompletedAt = Date() }
                continue
            }
            let netzPruefen = respectMetered && !mobilfunk && !mobilfunkFreigabe.contains(pin.pinId)
            if netzPruefen && isMetered {
                pin.lastCompletedAt = nil
                await vermerkeWartend(pin.pinId, true)
                continue
            }
            let ergebnis = await download(items: rest, apiClient: apiClient, bgContext: bgContext,
                                          netzPruefen: netzPruefen, pinId: pin.pinId)
            guard !verworfenePins.contains(pin.pinId) else { continue }
            await vermerkeWartend(pin.pinId, ergebnis.angehalten)
            if ergebnis.fehler > 0 {
                pin.lastError = Self.downloadFehlerText(fehler: ergebnis.fehler, von: rest.count)
                pin.lastCompletedAt = nil
            } else if !ergebnis.abgebrochen && !ergebnis.angehalten {
                pin.lastError = nil
                pin.lastCompletedAt = Date()
            } else {
                pin.lastCompletedAt = nil
            }
        }
        try? bgContext.save()

        await evictNoLongerPinned(container: container)
        AppLogger.cache.info("OfflineDownloadManager: Lauf beendet.")

        // Zahlen aus dem Fortschritt, bevor der Aufrufer ihn zurücksetzt.
        let (erledigt, gescheitert) = await MainActor.run {
            (OfflineSyncProgress.shared.completed, OfflineSyncProgress.shared.failed)
        }
        eintrag.ladeSek = Date().timeIntervalSince(ladeStart)
        eintrag.messung = sammler.isEmpty ? nil : sammler.zusammenfassung(ladeSek: eintrag.ladeSek ?? 0)
        eintrag.netzEnde = pfadText
        eintrag.netzWechsel = netzWechsel
        if shouldStop { eintrag.abbruchGrund = abbruchGrund ?? "unbekannt" }
        eintrag.fehler = gescheitert
        eintrag.geladen = max(0, erledigt - gescheitert)
        eintrag.ende = shouldStop ? .abgebrochen : (netzGestoppt ? .netzTeuer : .fertig)
        return true
    }

    /// Je Foto lädt genau eine Liste: die mit der besten Fassung, bei Gleichstand
    /// die frühere — auch wenn dafür ein **früherer** Vorschau-Posten einem späteren
    /// Original weicht (sonst lüde beides und die Vorschau würde verworfen). Eine
    /// Liste, die nur über WLAN darf, verdrängt aber nie einen Posten einer Liste mit
    /// Mobilfunk-Freigabe — sonst wartete das Foto unterwegs auf eine Quelle, die
    /// gerade nicht lädt.
    static func entdoppelt(_ listen: [(posten: [OfflineLadeposten], mobilfunk: Bool)]) -> [[OfflineLadeposten]] {
        func rang(_ f: OfflineFassung) -> Int { f == .original ? 1 : 0 }
        // assetId → alle (Liste, Rang).
        var vorkommen: [String: [(liste: Int, rang: Int)]] = [:]
        for (i, liste) in listen.enumerated() {
            for posten in liste.posten { vorkommen[posten.assetId, default: []].append((i, rang(posten.fassung))) }
        }
        return listen.enumerated().map { i, liste in
            liste.posten.filter { posten in
                let eigen = rang(posten.fassung)
                return !(vorkommen[posten.assetId] ?? []).contains { j in
                    j.liste != i
                        && (listen[j.liste].mobilfunk || !liste.mobilfunk)
                        && (j.rang > eigen || (j.rang == eigen && j.liste < i))
                }
            }
        }
    }

    // MARK: - Auflösung

    enum AufloesungsErgebnis: Equatable { case ok, fehler, gibtEsNichtMehr }

    /// Holt die Mitgliedschaft eines echten Albums vom Server und legt neue Assets an.
    @discardableResult
    private func resolveAlbumPin(_ pin: OfflinePin, apiClient: ImmichAPIClient, bgContext: ModelContext) async -> AufloesungsErgebnis {
        do {
            let detail = try await apiClient.getAlbumDetail(id: pin.targetId)

            Self.upsertCachedAssets(detail.assets, in: bgContext)

            pin.assetIds = detail.assets.map(\.id)
            pin.displayName = detail.albumName
            pin.lastResolvedAt = Date()
            pin.lastError = nil

            // Das alte Flag mitpflegen, solange es noch am Model steht — sonst zeigte ein
            // Downgrade auf eine ältere App-Version das Album als nicht offline an.
            let albumId = pin.targetId
            var albumDescriptor = FetchDescriptor<CachedAlbum>(predicate: #Predicate { $0.albumId == albumId })
            albumDescriptor.fetchLimit = 1
            if let cachedAlbum = try? bgContext.fetch(albumDescriptor).first {
                cachedAlbum.isMarkedForOffline = true
                cachedAlbum.assetIds = pin.assetIds
            }
            return .ok
        } catch {
            // Die zuletzt aufgelöste Liste bleibt stehen: Sie ist besser als keine, und
            // ohne sie flögen beim nächsten Aufräumen alle Dateien des Albums raus.
            //
            // `getAlbumDetail` prüft keinen Statuscode — ein 404/400/403 kommt hier
            // als Dekodierfehler an, genau wie ein kaputtes Netz. Unterschieden wird
            // deshalb über die Albenlisten: Liefern **beide** ohne Fehler und das
            // Album steht in keiner, gibt es es für dieses Konto nicht mehr. Scheitert
            // eine Liste, bleibt es beim vorsichtigen „vorübergehend". Die Dateien
            // bleiben liegen, bis der Nutzer freigibt (Einstellungen zeigen den Text).
            if await Self.albumFehltAufServer(pin.targetId, apiClient: apiClient) {
                pin.lastError = Self.albumWegText
                AppLogger.cache.info("OfflineDownloadManager: '\(pin.displayName)' gibt es auf dem Server nicht mehr.")
                return .gibtEsNichtMehr
            }
            pin.lastError = String(localized: "Couldn't load the album from the server: \(error.localizedDescription)")
            AppLogger.cache.error("OfflineDownloadManager: Auflösung von '\(pin.displayName)' fehlgeschlagen: \(error)")
            return .fehler
        }
    }

    /// Löst „Letzte Tage offline“ über die strukturierte Suche auf
    /// (``ZuletztOffline/filter(tage:jetzt:kalender:)``) und legt neue Assets an.
    ///
    /// Bei einem Fehler bleibt die alte Mitgliedschaft stehen — wie beim Album: Eine
    /// leere Liste ließe das Aufräumen alle Dateien des Fensters löschen, nur weil
    /// das Telefon gerade kein Netz hat. Bei Stufe „aus“ (Vermerk liegt noch, die
    /// Einstellung ist schon 0) wird nichts angefasst; den Vermerk räumt die
    /// Einstellung selbst ab.
    private func resolveZuletztPin(_ pin: OfflinePin, apiClient: ImmichAPIClient, bgContext: ModelContext) async {
        guard let filter = ZuletztOffline.filter(tage: ZuletztOffline.tage()) else { return }
        await resolveSuchPin(pin, filter: filter, apiClient: apiClient, bgContext: bgContext)
    }

    /// Gemeinsamer Weg der Vermerke, deren Mitgliedschaft eine Suche ist („Letzte
    /// Tage“, Favoriten, Personen): blättern, `CachedAsset` anlegen bzw. auffrischen.
    /// Bei einem Fehler bleibt die alte Mitgliedschaft stehen.
    private func resolveSuchPin(_ pin: OfflinePin, filter: SearchFilter, apiClient: ImmichAPIClient, bgContext: ModelContext) async {
        // Was die Wahl ausschließt („Videos: Keine“), kommt gar nicht erst in die
        // Mitgliedschaft — sonst zeigte die Kachel Videos, die nie geladen werden,
        // und ohne Netz blieben genau diese Kacheln leer. Ändert der Nutzer die Wahl,
        // löst `setzeZuletzt` neu auf.
        let videosAuch = wahlQuelle?(pin.pinId)?.ziel(istVideo: true) != nil || wahlQuelle == nil
        do {
            var ids: [String] = []
            var cursor: String?
            for _ in 0..<ZuletztOffline.maxSeiten {
                let seite = try await apiClient.searchAssets(query: AssetSearchQuery(
                    filter: filter,
                    orderBy: SearchOrder(field: .fileCreatedAt, direction: .desc),
                    cursor: cursor,
                    size: 1000
                ))
                let items = seite.items ?? []
                Self.upsertCachedAssets(items, in: bgContext)
                for asset in items {
                    if asset.isVideo && !videosAuch { continue }
                    ids.append(asset.id)
                }
                // Ende: nil **oder** leer (siehe `PhonePhotoFeed`).
                guard let weiter = seite.nextCursor, !weiter.isEmpty else { break }
                cursor = weiter
            }
            pin.assetIds = ids
            pin.lastResolvedAt = Date()
            pin.lastError = nil
        } catch {
            pin.lastError = String(localized: "Couldn't load \(pin.displayName) from the server: \(error.localizedDescription)")
            AppLogger.cache.error("OfflineDownloadManager: Auflösung „\(pin.pinId)“ fehlgeschlagen: \(error)")
        }
    }

    /// Lädt `CachedAsset`-Einträge für eine ID-Liste gebündelt in 500er-Paketen (`IN`-Abfragen)
    /// statt einzeln (`N+1`) oder mit unbegrenztem Prädikat.
    static func fetchCachedAssets(
        ids: [String],
        excludeTrashed: Bool = false,
        in context: ModelContext
    ) -> [CachedAsset] {
        guard !ids.isEmpty else { return [] }
        var uniqueIds: [String] = []
        uniqueIds.reserveCapacity(ids.count)
        var seen = Set<String>()
        seen.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            uniqueIds.append(id)
        }

        var result: [CachedAsset] = []
        result.reserveCapacity(uniqueIds.count)
        let batchSize = 500
        for start in stride(from: 0, to: uniqueIds.count, by: batchSize) {
            let chunk = Array(uniqueIds[start ..< min(start + batchSize, uniqueIds.count)])
            let descriptor: FetchDescriptor<CachedAsset>
            if excludeTrashed {
                descriptor = FetchDescriptor<CachedAsset>(
                    predicate: #Predicate<CachedAsset> { chunk.contains($0.assetId) && $0.isTrashed == false }
                )
            } else {
                descriptor = FetchDescriptor<CachedAsset>(
                    predicate: #Predicate<CachedAsset> { chunk.contains($0.assetId) }
                )
            }
            if let matches = try? context.fetch(descriptor) {
                result.append(contentsOf: matches)
            }
        }
        return result
    }

    /// Fügt Assets aus Alben oder Suchläufen gebündelt in SwiftData ein bzw. frischt sie auf,
    /// statt pro Asset eine einzelne Abfrage (`N+1`) abzusetzen.
    static func upsertCachedAssets(_ assets: [Asset], in bgContext: ModelContext) {
        guard !assets.isEmpty else { return }
        let matches = fetchCachedAssets(ids: assets.map(\.id), in: bgContext)
        var existingById: [String: CachedAsset] = [:]
        existingById.reserveCapacity(matches.count + assets.count)
        for match in matches {
            existingById[match.assetId] = match
        }

        for asset in assets {
            if let existing = existingById[asset.id] {
                _ = existing.update(from: asset)
            } else {
                let inserted = CachedAsset(from: asset)
                bgContext.insert(inserted)
                existingById[asset.id] = inserted
            }
        }
    }

    static var personWegText: String {
        String(localized: "This person no longer exists on the server. Remove it to free up space.")
    }

    static var albumWegText: String {
        String(localized: "This album no longer exists on the server, or you no longer have access. Remove it to free up space.")
    }

    static func downloadFehlerText(fehler: Int, von gesamt: Int) -> String {
        String(localized: "\(fehler) of \(gesamt) files couldn't be downloaded.")
    }

    private static func albumFehltAufServer(_ albumId: String, apiClient: ImmichAPIClient) async -> Bool {
        do {
            let eigene = try await apiClient.getAlbums()
            if eigene.contains(where: { $0.id == albumId }) { return false }
            let geteilte = try await apiClient.getSharedAlbums()
            return !geteilte.contains(where: { $0.id == albumId })
        } catch {
            return false
        }
    }

    private static func pinExistiert(_ pinId: String, in container: ModelContainer) -> Bool {
        var d = FetchDescriptor<OfflinePin>(predicate: #Predicate { $0.pinId == pinId })
        d.fetchLimit = 1
        return ((try? ModelContext(container).fetchCount(d)) ?? 0) > 0
    }

    private func applySmartResolution(_ resolution: SmartAlbumResolution?, to pin: OfflinePin) {
        switch resolution {
        case .resolved(let ids):
            pin.assetIds = Array(ids)
            pin.lastResolvedAt = Date()
            pin.lastError = nil
        case .skipped(let reason):
            // Wie oben: alte Liste behalten. Ein übersprungener Lauf ist keine Aussage
            // darüber, dass das Album leer wäre.
            pin.lastError = reason
            AppLogger.cache.info("OfflineDownloadManager: '\(pin.displayName)' übersprungen — \(reason)")
        case .none:
            pin.lastError = "Das Smart Album gibt es nicht mehr."
        }
    }

    // MARK: - Downloads

    /// Welche der IDs haben noch keine Datei auf der Platte?
    private func missingDownloads(
        for assetIds: [String],
        in bgContext: ModelContext
    ) -> [(assetId: String, monthKey: String)] {
        Self.fehlendeDateien(for: assetIds, in: bgContext)
    }

    /// Fragt nur die IDs des Vermerks ab, in 500er-Häppchen per `IN`.
    ///
    /// Vorher holte ein einziger Fetch **alle** Assets ohne lokale Datei und filterte
    /// danach im Speicher. Weil fast keines eine lokale Datei hat, waren das auf dem
    /// Bestand vom 21.09.2026 123 436 von 124 692 `CachedAsset`-Objekten — für einen
    /// Vermerk mit rund 240 Assets. Das kostete je Lauf (alle 15 min, solange die
    /// App offen ist) rund 10 s CPU am Stück und hob den Speicher kurz auf ~390 MB.
    /// Die Häppchengröße ist dieselbe wie im EXIF-Abgleich von `SyncEngine`.
    ///
    /// Reihenfolge wie im Vermerk, doppelte IDs einmal.
    ///
    /// Ein `localFilePath`, dessen Datei fehlt, zählt als fehlend: Nach einer
    /// Geräte-Wiederherstellung kommt der Store mit, die Offline-Ablage
    /// (vom Backup ausgenommen) nicht. `dateiDa` nur für Tests.
    static func fehlendeDateien(
        for assetIds: [String],
        in context: ModelContext,
        dateiDa: (String) -> Bool = { LocalFileCacheManager.localFileURL(forPath: $0) != nil }
    ) -> [(assetId: String, monthKey: String)] {
        guard !assetIds.isEmpty else { return [] }
        var gesehen = Set<String>()
        let eindeutig = assetIds.filter { gesehen.insert($0).inserted }

        var fehlend: [String: String] = [:]   // assetId → monthKey
        var hatAktualisiert = false
        var start = 0
        while start < eindeutig.count {
            let ids = Set(eindeutig[start..<min(start + 500, eindeutig.count)])
            start += 500
            let descriptor = FetchDescriptor<CachedAsset>(
                predicate: #Predicate<CachedAsset> {
                    ids.contains($0.assetId) && $0.isTrashed == false
                }
            )
            guard let treffer = try? context.fetch(descriptor) else { continue }
            for asset in treffer {
                if let pfad = asset.localFilePath, dateiDa(pfad) { continue }
                if let vorhandenerPfad = LocalFileCacheManager.existingCachedPath(assetId: asset.assetId, monthKey: asset.monthKey, fassung: .original),
                   dateiDa(vorhandenerPfad) {
                    asset.localFilePath = vorhandenerPfad
                    hatAktualisiert = true
                    continue
                }
                fehlend[asset.assetId] = asset.monthKey
            }
        }
        if hatAktualisiert {
            try? context.save()
        }
        return eindeutig.compactMap { id in fehlend[id].map { (assetId: id, monthKey: $0) } }
    }

    /// Fehlende Dateien eines Vermerks **mit** Offline-Wahl (iOS).
    ///
    /// Anders als ohne Wahl zählt hier auch ein Asset mit Datei als fehlend, wenn die
    /// vorhandene Fassung nicht reicht (Vorschau liegt da, Original ist gewünscht).
    /// Reihenfolge: erst Fotos, dann Videos, je neueste zuerst — so ist ein großes
    /// Album nach Minuten brauchbar, nicht erst nach dem letzten Video.
    static func fehlendeDateien(
        for assetIds: [String],
        in context: ModelContext,
        wahl: OfflineWahl,
        dateiDa: (String) -> Bool = { LocalFileCacheManager.localFileURL(forPath: $0) != nil }
    ) -> [OfflineLadeposten] {
        guard !assetIds.isEmpty else { return [] }
        let eindeutig = Array(Set(assetIds))
        var fotos: [(datum: String, posten: OfflineLadeposten)] = []
        var videos: [(datum: String, posten: OfflineLadeposten)] = []

        var hatAktualisiert = false
        var start = 0
        while start < eindeutig.count {
            let ids = Set(eindeutig[start..<min(start + 500, eindeutig.count)])
            start += 500
            let descriptor = FetchDescriptor<CachedAsset>(
                predicate: #Predicate<CachedAsset> { ids.contains($0.assetId) && $0.isTrashed == false }
            )
            guard let treffer = try? context.fetch(descriptor) else { continue }
            for asset in treffer {
                let istVideo = asset.type == AssetType.video.rawValue
                guard let ziel = wahl.ziel(istVideo: istVideo) else { continue }
                if let pfad = asset.localFilePath,
                   wahl.reicht(OfflineFassung.aus(pfad: pfad), istVideo: istVideo),
                   dateiDa(pfad) { continue }
                if let vorhandenerPfad = LocalFileCacheManager.existingCachedPath(assetId: asset.assetId, monthKey: asset.monthKey, fassung: ziel),
                   dateiDa(vorhandenerPfad) {
                    asset.localFilePath = vorhandenerPfad
                    hatAktualisiert = true
                    continue
                }
                let posten = OfflineLadeposten(assetId: asset.assetId, monthKey: asset.monthKey, fassung: ziel)
                if istVideo {
                    videos.append((asset.fileCreatedAt, posten))
                } else {
                    fotos.append((asset.fileCreatedAt, posten))
                }
            }
        }
        if hatAktualisiert {
            try? context.save()
        }
        let neuesteZuerst: ((datum: String, posten: OfflineLadeposten), (datum: String, posten: OfflineLadeposten)) -> Bool = {
            $0.datum != $1.datum ? $0.datum > $1.datum : $0.posten.assetId < $1.posten.assetId
        }
        return fotos.sorted(by: neuesteZuerst).map(\.posten) + videos.sorted(by: neuesteZuerst).map(\.posten)
    }

    /// Lädt die Dateien mit begrenzter Parallelität und schreibt die Pfade gebündelt zurück.
    /// - Returns: Fehlschläge und ob der Lauf wegen teuren Netzes vor einer Datei anhielt.
    private func download(
        items: [OfflineLadeposten],
        apiClient: ImmichAPIClient,
        bgContext: ModelContext,
        netzPruefen: Bool,
        pinId: String
    ) async -> (fehler: Int, angehalten: Bool, abgebrochen: Bool) {
        var failures = 0
        var angehalten = false
        var abgebrochen = false
        var pending: [(assetId: String, path: String)] = []
        var index = 0

        await withTaskGroup(of: (String, String?).self) { group in
            func addNext() {
                guard index < items.count else { return }
                let verworfen = verworfenePins.contains(pinId)
                if shouldStop || verworfen { abgebrochen = true; return }
                // `isMetered` kann sich zwischen zwei Dateien ändern: Die Gruppe wartet
                // bei `for await`, dabei läuft `updateMeteredStatus` auf diesem Actor.
                if netzPruefen, isMetered { angehalten = true; return }
                let item = items[index]
                index += 1
                group.addTask {
                    let box = DateiBox()
                    let beginn = Date()
                    await self.updateProgress { $0.anfragen[item.assetId] = beginn }
                    do {
                        let path = try await OfflineWiederholung.mitWiederholung {
                            box.neuerVersuch()
                            return try await LocalFileCacheManager.downloadToCache(
                                assetId: item.assetId,
                                monthKey: item.monthKey,
                                fassung: item.fassung,
                                apiClient: apiClient,
                                metrik: { box.setze($0) }
                            )
                        }
                        await self.nimmMessung(OfflineDateiMessung(
                            gesamtSek: Date().timeIntervalSince(beginn), transfer: box.metrik,
                            versuche: box.versuche, fehler: nil, zeitueberschreitung: false))
                        return (item.assetId, path)
                    } catch {
                        let art = OfflineDateiMessung.schluessel(fuer: error)
                        await self.nimmMessung(OfflineDateiMessung(
                            gesamtSek: Date().timeIntervalSince(beginn), transfer: box.metrik,
                            versuche: box.versuche, fehler: art.text, zeitueberschreitung: art.zeitueberschreitung))
                        AppLogger.cache.error("OfflineDownloadManager: Download von \(item.assetId) fehlgeschlagen: \(error)")
                        await self.merkeDownloadFehler(error)
                        return (item.assetId, nil)
                    }
                }
            }

            for _ in 0..<Self.maxConcurrentDownloads { addNext() }

            for await (assetId, path) in group {
                if let path {
                    pending.append((assetId, path))
                } else {
                    failures += 1
                }

                await updateProgress { p in
                    p.completed += 1
                    if path == nil { p.failed += 1 }
                    p.anfragen[assetId] = nil
                    p.letzteDatei = Date()
                }

                if pending.count >= Self.persistBatchSize {
                    persist(pending, in: bgContext)
                    pending.removeAll(keepingCapacity: true)
                }

                addNext()
            }
        }

        persist(pending, in: bgContext)
        return (failures, angehalten, abgebrochen)
    }

    private func persist(_ results: [(assetId: String, path: String)], in bgContext: ModelContext) {
        guard !results.isEmpty else { return }
        for result in results {
            let assetId = result.assetId
            var descriptor = FetchDescriptor<CachedAsset>(predicate: #Predicate { $0.assetId == assetId })
            descriptor.fetchLimit = 1
            guard let asset = try? bgContext.fetch(descriptor).first else {
                // Asset weg (Abmelden/Kontowechsel leerte den Store mitten im
                // Laden) — die frische Datei hält sonst niemand mehr.
                if let url = LocalFileCacheManager.localFileURL(forPath: result.path) {
                    try? FileManager.default.removeItem(at: url)
                }
                continue
            }
            // Zwei Vermerke mit verschiedener Wahl teilen sich ein Asset, und beide
            // Arbeitslisten entstanden, bevor etwas geladen war: Ein Original wird
            // nie gegen eine kleinere Fassung getauscht — die neue Datei geht.
            if let alt = asset.localFilePath, alt != result.path,
               OfflineFassung.aus(pfad: alt) == .original,
               OfflineFassung.aus(pfad: result.path) != .original,
               LocalFileCacheManager.localFileURL(forPath: alt) != nil {
                if let neuURL = LocalFileCacheManager.localFileURL(forPath: result.path) {
                    try? FileManager.default.removeItem(at: neuURL)
                }
                continue
            }
            // Aufgewertet (Vorschau → Original)? Sonst bliebe die alte Datei verwaist.
            // Ohne Wahl (Mac) kommt hier nur an, was vorher gar keine Datei hatte.
            if let alt = asset.localFilePath, alt != result.path,
               let altURL = LocalFileCacheManager.localFileURL(forPath: alt) {
                try? FileManager.default.removeItem(at: altURL)
            }
            asset.localFilePath = result.path
        }
        try? bgContext.save()
    }

    // MARK: - Aufräumen

    /// Räumt Dateien weg, die nach dieser Auflösung kein Vermerk mehr hält.
    ///
    /// Nötig, weil ein Smart Album seine Mitgliedschaft ändern kann: Was gestern noch
    /// „letzte 30 Tage" war, ist heute draußen. Ohne diesen Schritt wüchse der
    /// Offline-Bestand nur noch.
    private func evictNoLongerPinned(container: ModelContainer) async {
        let cacheDays = AppEnvironment.defaults.integer(forKey: "localFileCacheDays")
        await LocalFileCacheManager.shared.evictUnpinned(container: container, cacheDays: cacheDays)
    }

    // MARK: - Fortschritt

    private func vermerkeWartend(_ pinId: String, _ wartet: Bool) async {
        if wartet && verworfenePins.contains(pinId) { return }
        await updateProgress { p in
            if wartet {
                // Freigegeben, während der Lauf das Album noch trug: Marke nicht
                // wieder setzen (die Prüfung hier ist auf dem MainActor und damit
                // geordnet mit `markiereFreigegeben`).
                guard !p.freigegeben.contains(pinId) else { return }
                p.wartetAufWLAN.insert(pinId)
            } else {
                p.wartetAufWLAN.remove(pinId)
            }
        }
    }

    private func updateProgress(_ mutate: @escaping @Sendable @MainActor (OfflineSyncProgress) -> Void) async {
        await MainActor.run { mutate(OfflineSyncProgress.shared) }
    }
}
