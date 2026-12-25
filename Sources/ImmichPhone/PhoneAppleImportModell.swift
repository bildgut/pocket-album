import Foundation
import Observation

/// Zustand und Auswahlmodell für das Reise-Import-Blatt („Neu auf diesem iPhone“).
@Observable @MainActor
final class PhoneAppleImportModell {

    enum ScanPhase: Equatable, Sendable {
        case bereit
        case laedtListe
        case prueft(geprueft: Int, gesamt: Int)
        case fertig
        case fehler(String)
    }

    var quelle: PhoneImportQuelle
    private(set) var alben: [PhoneAppleAlbumInfo] = []
    private(set) var kandidaten: [PhoneImportKandidat] = []
    var ausgewaehlt: Set<String> = []
    var zeigeBereitsGesicherte: Bool = false
    var zielAlbumId: String?
    var nurWLAN: Bool {
        didSet {
            PhoneImportEinstellungen.setzeNurWLAN(nurWLAN, defaults: defaults)
        }
    }
    private(set) var scanPhase: ScanPhase = .bereit

    private let photoQuelle: any PhonePhotoAssetQuelle
    private let defaults: UserDefaults
    private var scanLauf: UInt64 = 0
    private var scanTask: Task<Void, Never>?

    init(
        festesZielAlbumId: String? = nil,
        photoQuelle: any PhonePhotoAssetQuelle = PhonePhotoKitQuelle(),
        defaults: UserDefaults = AppEnvironment.defaults
    ) {
        self.quelle = .zeitraum(PhoneImportEinstellungen.zeitraum(defaults: defaults))
        self.zielAlbumId = festesZielAlbumId
        self.nurWLAN = PhoneImportEinstellungen.nurWLAN(defaults: defaults)
        self.photoQuelle = photoQuelle
        self.defaults = defaults
    }

    // MARK: - Abgeleitete Kennzahlen

    var sichtbareKandidaten: [PhoneImportKandidat] {
        if zeigeBereitsGesicherte {
            return kandidaten
        }
        return kandidaten.filter {
            if case .bereitsAufServer = $0.status { return false }
            return true
        }
    }

    var anzahlNeu: Int {
        kandidaten.filter {
            if case .neu = $0.status { return true }
            return false
        }.count
    }

    var anzahlICloud: Int {
        kandidaten.filter {
            if case .nurInICloud = $0.status { return true }
            return false
        }.count
    }

    var anzahlBereitsAufServer: Int {
        kandidaten.filter {
            if case .bereitsAufServer = $0.status { return true }
            return false
        }.count
    }

    var anzahlAusgewaehlt: Int {
        ausgewaehlt.count
    }

    var ausgewaehlteKandidaten: [PhoneImportKandidat] {
        kandidaten.filter { ausgewaehlt.contains($0.id) }
    }

    var istScannenAktiv: Bool {
        switch scanPhase {
        case .laedtListe, .prueft:
            return true
        case .bereit, .fertig, .fehler:
            return false
        }
    }

    // MARK: - Auswahl

    func waehleQuelle(_ neueQuelle: PhoneImportQuelle, apiClient: ImmichAPIClient) async {
        quelle = neueQuelle
        if case .zeitraum(let zeitraum) = neueQuelle {
            PhoneImportEinstellungen.setzeZeitraum(zeitraum, defaults: defaults)
        }
        await ladeUndPruefe(apiClient: apiClient)
    }

    func toggleAuswahl(_ id: String) {
        if ausgewaehlt.contains(id) {
            ausgewaehlt.remove(id)
        } else {
            ausgewaehlt.insert(id)
        }
    }

    func waehleAlleNeuen() {
        ausgewaehlt = Set(kandidaten.filter(\.istNeuOderICloud).map(\.id))
    }

    func hebeAuswahlAuf() {
        ausgewaehlt.removeAll()
    }

    // MARK: - Laden & Prüfen

    func ladeUndPruefe(apiClient: ImmichAPIClient) async {
        scanTask?.cancel()
        scanLauf &+= 1
        let meinLauf = scanLauf

        scanPhase = .laedtListe
        ausgewaehlt.removeAll()

        let task = Task { [weak self] in
            guard let self else { return }
            if self.alben.isEmpty {
                let geladeneAlben = await self.photoQuelle.ladeAlben()
                guard !Task.isCancelled, self.scanLauf == meinLauf else { return }
                self.alben = geladeneAlben
            }

            let rohKandidaten = await self.photoQuelle.ladeKandidaten(quelle: self.quelle)
            guard !Task.isCancelled, self.scanLauf == meinLauf else { return }

            self.kandidaten = rohKandidaten
            if rohKandidaten.isEmpty {
                self.scanPhase = .fertig
                return
            }

            self.scanPhase = .prueft(geprueft: 0, gesamt: rohKandidaten.count)
            let dienst = PhoneAppleImportDienst(quelle: self.photoQuelle, apiClient: apiClient)
            let geprueft = await dienst.pruefeKandidaten(rohKandidaten) { [weak self] geprueftAnzahl, gesamtAnzahl in
                Task { @MainActor [weak self] in
                    guard let self, self.scanLauf == meinLauf else { return }
                    self.scanPhase = .prueft(geprueft: geprueftAnzahl, gesamt: gesamtAnzahl)
                }
            }

            guard !Task.isCancelled, self.scanLauf == meinLauf else { return }
            self.kandidaten = geprueft
            self.waehleAlleNeuen()
            self.scanPhase = .fertig
        }

        scanTask = task
        await task.value
    }

    func scanAbbrechen() {
        scanTask?.cancel()
        scanTask = nil
    }

    // MARK: - Upload starten

    /// Startet den Upload über `PhoneImportFortschritt`, sodass er beim Schließen des Sheets weiterläuft.
    /// - Returns: `false`, wenn wegen „Nur WLAN“ über Mobilfunk zuerst eine Bestätigung nötig ist.
    @discardableResult
    func starteUpload(
        apiClient: ImmichAPIClient,
        fortschritt: PhoneImportFortschritt = .shared,
        istTeuresNetz: Bool = PhoneNetzMonitor.shared.istTeuer,
        erzwingeMobilfunk: Bool = false,
        onFertig: (@MainActor (PhoneImportZusammenfassung) -> Void)? = nil
    ) -> Bool {
        let zuLaden = ausgewaehlteKandidaten
        guard !zuLaden.isEmpty else { return true }
        guard PhoneImportNetzRegel.darfLaden(
            nurWLAN: nurWLAN,
            istTeuer: istTeuresNetz,
            erzwingeMobilfunk: erzwingeMobilfunk
        ) else {
            return false
        }

        let targetAlbumId = zielAlbumId
        let dienst = PhoneAppleImportDienst(quelle: photoQuelle, apiClient: apiClient)
        let uploadTask = Task.detached(priority: .userInitiated) {
            let ergebnis = await dienst.ladeKandidatenHoch(
                zuLaden,
                targetAlbumId: targetAlbumId,
                fortschritt: fortschritt
            )
            await MainActor.run {
                onFertig?(ergebnis)
            }
        }
        fortschritt.starte(gesamt: zuLaden.count, task: uploadTask)
        return true
    }
}
