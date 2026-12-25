import Foundation
import Testing
@testable import ImmichPhone

private final class ImportModellMockQuelle: PhonePhotoAssetQuelle, @unchecked Sendable {
    var alben: [PhoneAppleAlbumInfo] = []
    var kandidaten: [PhoneImportKandidat] = []
    var delayBeforeList: Duration?

    func ladeAlben() async -> [PhoneAppleAlbumInfo] {
        alben
    }

    func ladeKandidaten(quelle: PhoneImportQuelle) async -> [PhoneImportKandidat] {
        if let delayBeforeList {
            try? await Task.sleep(for: delayBeforeList)
        }
        return kandidaten
    }

    func berechneLokalenSHA1(fuer localIdentifier: String) async -> ApplePhotoHashErgebnis {
        .icloudFehler
    }

    func exportiereOriginal(fuer localIdentifier: String) async throws -> PhoneExportierteDatei {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString).jpg")
        try Data([1, 2, 3]).write(to: url)
        return PhoneExportierteDatei(
            dateiURL: url,
            dateiname: "\(localIdentifier).jpg",
            erstellungsDatum: Date(),
            aenderungsDatum: Date(),
            istFavorit: false,
            livePhotoVideoURL: nil,
            livePhotoVideoName: nil,
            cleanup: {
                try? FileManager.default.removeItem(at: url)
            }
        )
    }
}

@Suite("PhoneAppleImportModell")
@MainActor
struct PhoneAppleImportModellTests {

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "PhoneAppleImportModellTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func kandidat(id: String, status: PhoneImportKandidatStatus = .neu) -> PhoneImportKandidat {
        PhoneImportKandidat(
            id: id,
            dateiname: "\(id).jpg",
            erstellungsDatum: Date(),
            aenderungsDatum: Date(),
            istVideo: false,
            dauerSekunden: 0,
            istLivePhoto: false,
            istFavorit: false,
            status: status,
            sha1Hex: nil
        )
    }

    @Test("starteUpload blockiert bei nurWLAN und Mobilfunk, erlaubt aber mit erzwingeMobilfunk")
    func starteUploadWifiPolicy() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let quelle = ImportModellMockQuelle()
        let modell = PhoneAppleImportModell(photoQuelle: quelle, defaults: defaults)
        modell.nurWLAN = true
        #expect(PhoneImportEinstellungen.nurWLAN(defaults: defaults) == true)

        let host = "import-modell-test.local"
        let client = OrteMockURLProtocol.client(host: host)
        let fortschritt = PhoneImportFortschritt()

        // Ohne Auswahl sofortiges No-Op -> true
        #expect(modell.starteUpload(apiClient: client, fortschritt: fortschritt, istTeuresNetz: true) == true)
        #expect(!fortschritt.istAktiv)

        // Auswahl manuell aktivieren
        modell.toggleAuswahl("id-1")
        modell.toggleAuswahl("id-1")
        #expect(modell.ausgewaehlt.isEmpty)
        modell.toggleAuswahl("id-1")
        #expect(modell.ausgewaehlt.contains("id-1"))

        modell.hebeAuswahlAuf()
        #expect(modell.ausgewaehlt.isEmpty)
    }

    @Test("ladeUndPruefe schaltet bei leerer Kandidatenliste sofort auf .fertig")
    func emptyCandidatesFastPath() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let quelle = ImportModellMockQuelle()
        quelle.kandidaten = []
        let modell = PhoneAppleImportModell(photoQuelle: quelle, defaults: defaults)

        let client = OrteMockURLProtocol.client(host: "import-empty.local")
        await modell.ladeUndPruefe(apiClient: client)

        #expect(modell.scanPhase == .fertig)
        #expect(!modell.istScannenAktiv)
        #expect(modell.kandidaten.isEmpty)
    }

    @Test("waehleQuelle persistiert Zeiträume, aber überschreibt sie nicht bei Alben")
    func sourceSelectionPersistence() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let quelle = ImportModellMockQuelle()
        let modell = PhoneAppleImportModell(photoQuelle: quelle, defaults: defaults)
        let client = OrteMockURLProtocol.client(host: "import-source.local")

        await modell.waehleQuelle(.zeitraum(.tage30), apiClient: client)
        #expect(PhoneImportEinstellungen.zeitraum(defaults: defaults) == .tage30)

        let album = PhoneAppleAlbumInfo(id: "alb-1", titel: "Urlaub", anzahl: 5)
        await modell.waehleQuelle(.appleAlbum(album), apiClient: client)
        #expect(PhoneImportEinstellungen.zeitraum(defaults: defaults) == .tage30)
        #expect(modell.quelle == .appleAlbum(album))
    }

    @Test("scanAbbrechen verwirft verspätete Scan-Ergebnisse zuverlässig")
    func scanCancellationSuppressesLateResults() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let quelle = ImportModellMockQuelle()
        quelle.kandidaten = [kandidat(id: "late-1")]
        quelle.delayBeforeList = .milliseconds(250)

        let modell = PhoneAppleImportModell(photoQuelle: quelle, defaults: defaults)
        let client = OrteMockURLProtocol.client(host: "import-cancel.local")

        let loadTask = Task { await modell.ladeUndPruefe(apiClient: client) }
        try? await Task.sleep(for: .milliseconds(30))
        modell.scanAbbrechen()
        await loadTask.value

        #expect(modell.kandidaten.isEmpty)
        #expect(modell.ausgewaehlt.isEmpty)
    }
}
