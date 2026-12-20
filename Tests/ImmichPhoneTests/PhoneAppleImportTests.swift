import CryptoKit
import Foundation
import Testing
@testable import ImmichPhone

// MARK: - Mock Photo Source

private final class MockPhonePhotoAssetQuelle: PhonePhotoAssetQuelle, @unchecked Sendable {
    var alben: [PhoneAppleAlbumInfo] = []
    var kandidatenByQuelle: [PhoneImportQuelle: [PhoneImportKandidat]] = [:]
    var hashes: [String: ApplePhotoHashErgebnis] = [:]
    var dateiInhalte: [String: Data] = [:]
    var liveVideoInhalte: [String: Data] = [:]
    var verzoegerungVorExport: Duration?
    var fehlerBeiExportIds: Set<String> = []

    private let lock = NSLock()
    private(set) var exportierteOrdner: [URL] = []

    func ladeAlben() async -> [PhoneAppleAlbumInfo] {
        alben
    }

    func ladeKandidaten(quelle: PhoneImportQuelle) async -> [PhoneImportKandidat] {
        kandidatenByQuelle[quelle] ?? []
    }

    func berechneLokalenSHA1(fuer localIdentifier: String) async -> ApplePhotoHashErgebnis {
        hashes[localIdentifier] ?? .icloudFehler
    }

    func exportiereOriginal(fuer localIdentifier: String) async throws -> PhoneExportierteDatei {
        if let verzoegerungVorExport {
            try await Task.sleep(for: verzoegerungVorExport)
        }
        if fehlerBeiExportIds.contains(localIdentifier) {
            throw APIError.operationFailed("Export failed in mock")
        }

        let dir = FileManager.default.temporaryDirectory
            .appending(path: "pocket-import-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.withLock { exportierteOrdner.append(dir) }

        let daten = dateiInhalte[localIdentifier] ?? Data("default-\(localIdentifier)".utf8)
        let dateiname = "\(localIdentifier).jpg"
        let url = dir.appending(path: dateiname)
        try daten.write(to: url)

        var liveURL: URL?
        var liveName: String?
        if let liveData = liveVideoInhalte[localIdentifier] {
            let vName = "\(localIdentifier).mov"
            let vURL = dir.appending(path: vName)
            try liveData.write(to: vURL)
            liveURL = vURL
            liveName = vName
        }

        let datum = Date(timeIntervalSince1970: 1_700_000_000)
        return PhoneExportierteDatei(
            dateiURL: url,
            dateiname: dateiname,
            erstellungsDatum: datum,
            aenderungsDatum: datum,
            istFavorit: true,
            livePhotoVideoURL: liveURL,
            livePhotoVideoName: liveName,
            cleanup: {
                try? FileManager.default.removeItem(at: dir)
            }
        )
    }

    static func sha1Hex(of data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Tests

@Suite("Apple-Fotos-Import (Stufe 1 & 2)", .serialized)
struct PhoneAppleImportTests {

    private let host = "apple-import.test"

    // MARK: - 1. Upload-API & FileSHA1Hasher

    @Test("FileSHA1Hasher liefert exakten SHA-1 und nil bei fehlender Datei")
    func fileSHA1Hasher() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sha1-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appending(path: "bild.jpg")
        let payload = Data("Hallo Pocket Album".utf8)
        try payload.write(to: fileURL)

        let expected = MockPhonePhotoAssetQuelle.sha1Hex(of: payload)
        #expect(FileSHA1Hasher.sha1Hex(url: fileURL) == expected)

        let missingURL = dir.appending(path: "gibts-nicht.jpg")
        #expect(FileSHA1Hasher.sha1Hex(url: missingURL) == nil)
    }

    @Test("ImmichAPIClient.uploadAsset sendet Multipart-Felder, Checksum und Auth-Header")
    func uploadAssetMultipartUndAuth() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "upload-api-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appending(path: "urlaub.jpg")
        let payload = Data("JPEG-BYTES-123".utf8)
        try payload.write(to: fileURL)
        let sha1 = MockPhonePhotoAssetQuelle.sha1Hex(of: payload)

        let mitschnitt = OrteMitschnitt()
        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            mitschnitt.merke(request, koerper)
            return (201, Data(#"{"id":"srv-99","status":"created"}"#.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let client = OrteMockURLProtocol.client(host: host)
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let result = try await client.uploadAsset(
            fileURL: fileURL,
            fileName: "urlaub.jpg",
            fileCreatedAt: created,
            fileModifiedAt: created,
            isFavorite: true,
            livePhotoVideoId: "live-vid-7",
            checksumHex: sha1
        )

        #expect(result == ImmichUploadResult(id: "srv-99", isDuplicate: false, status: "created"))

        let aufnahme = try #require(mitschnitt.alle.first)
        #expect(aufnahme.request.url?.path == "/api/assets")
        #expect(aufnahme.request.httpMethod == "POST")
        #expect(aufnahme.request.value(forHTTPHeaderField: "x-api-key") == "test")
        #expect(aufnahme.request.value(forHTTPHeaderField: "x-immich-checksum") == sha1)

        let bodyText = String(decoding: aufnahme.koerper, as: UTF8.self)
        #expect(!bodyText.contains("name=\"deviceId\""))
        #expect(!bodyText.contains("name=\"deviceAssetId\""))
        #expect(bodyText.contains("name=\"isFavorite\"\r\n\r\ntrue"))
        #expect(bodyText.contains("name=\"livePhotoVideoId\"\r\n\r\nlive-vid-7"))
        #expect(bodyText.contains("filename=\"urlaub.jpg\""))
        #expect(bodyText.contains("JPEG-BYTES-123"))

        // Bearer-Token-Auth ebenfalls prüfen (OIDC/Passkey)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OrteMockURLProtocol.self]
        let bearerClient = ImmichAPIClient(
            baseURL: URL(string: "https://\(host)")!,
            apiKey: "",
            sessionToken: "oidc-bearer-xyz",
            sessionConfiguration: config
        )
        _ = try await bearerClient.uploadAsset(
            fileURL: fileURL,
            fileName: "urlaub.jpg",
            fileCreatedAt: created,
            fileModifiedAt: created
        )
        let zweite = try #require(mitschnitt.alle.last)
        #expect(zweite.request.value(forHTTPHeaderField: "Authorization") == "Bearer oidc-bearer-xyz")
    }

    @Test("ImmichAPIClient.uploadAsset erkennt Duplikate und HTTP-Fehler")
    func uploadAssetDuplikatUndFehler() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "upload-dup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appending(path: "dup.jpg")
        try Data("DUP".utf8).write(to: fileURL)

        OrteMockURLProtocol.registriere(host: host) { _, _ in
            (200, Data(#"{"id":"srv-dup","status":"duplicate"}"#.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let client = OrteMockURLProtocol.client(host: host)
        let dup = try await client.uploadAsset(
            fileURL: fileURL,
            fileName: "dup.jpg",
            fileCreatedAt: Date(),
            fileModifiedAt: Date()
        )
        #expect(dup.isDuplicate)
        #expect(dup.id == "srv-dup")

        OrteMockURLProtocol.registriere(host: host) { _, _ in (500, Data()) }
        await #expect(throws: APIError.httpError(500)) {
            _ = try await client.uploadAsset(
                fileURL: fileURL,
                fileName: "dup.jpg",
                fileCreatedAt: Date(),
                fileModifiedAt: Date()
            )
        }
    }

    // MARK: - 2. Konfiguration, Netzregel & Einstellungen

    @Test("Zeitraum berechnet korrekte Startdaten und nil für Alle Fotos")
    func zeitraumStartDatum() {
        var kalender = Calendar(identifier: .gregorian)
        kalender.timeZone = TimeZone(secondsFromGMT: 0)!
        let ref = kalender.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 18, minute: 30))!

        #expect(PhoneImportZeitraum.tage7.startDatum(ab: ref, kalender: kalender) == kalender.date(from: DateComponents(year: 2026, month: 12, day: 14)))
        #expect(PhoneImportZeitraum.tage14.startDatum(ab: ref, kalender: kalender) == kalender.date(from: DateComponents(year: 2026, month: 12, day: 7)))
        #expect(PhoneImportZeitraum.tage30.startDatum(ab: ref, kalender: kalender) == kalender.date(from: DateComponents(year: 2026, month: 11, day: 21)))
        #expect(PhoneImportZeitraum.alle.startDatum(ab: ref, kalender: kalender) == nil)
    }

    @Test("Netzregel und Einstellungen respektieren Nur-WLAN-Vorgabe")
    func netzRegelUndEinstellungen() {
        #expect(PhoneImportNetzRegel.darfLaden(nurWLAN: true, istTeuer: false, erzwingeMobilfunk: false))
        #expect(!PhoneImportNetzRegel.darfLaden(nurWLAN: true, istTeuer: true, erzwingeMobilfunk: false))
        #expect(PhoneImportNetzRegel.darfLaden(nurWLAN: true, istTeuer: true, erzwingeMobilfunk: true))
        #expect(PhoneImportNetzRegel.darfLaden(nurWLAN: false, istTeuer: true, erzwingeMobilfunk: false))

        let suite = "PhoneAppleImportTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PhoneImportEinstellungen.nurWLAN(defaults: defaults))
        #expect(PhoneImportEinstellungen.zeitraum(defaults: defaults) == .tage14)

        PhoneImportEinstellungen.setzeNurWLAN(false, defaults: defaults)
        PhoneImportEinstellungen.setzeZeitraum(.tage30, defaults: defaults)
        #expect(!PhoneImportEinstellungen.nurWLAN(defaults: defaults))
        #expect(PhoneImportEinstellungen.zeitraum(defaults: defaults) == .tage30)
    }

    // MARK: - 3. Preflight-Scan, Upload, Live Photo, Album & Abbruch

    @Test("Preflight markiert Duplikate, neue Fotos und iCloud-Platzhalter sauber")
    func preflightScan() async {
        let quelle = MockPhonePhotoAssetQuelle()
        let kNeu = makeKandidat(id: "k-neu")
        let kDup = makeKandidat(id: "k-dup")
        let kCloud = makeKandidat(id: "k-cloud")

        quelle.hashes = [
            "k-neu": .hash("sha-neu"),
            "k-dup": .hash("sha-dup"),
            "k-cloud": .icloudFehler
        ]

        OrteMockURLProtocol.registriere(host: host) { _, _ in
            let json = """
            {"results":[
                {"id":"k-neu","action":"accept","assetId":null,"isTrashed":null,"reason":null},
                {"id":"k-dup","action":"reject","assetId":"srv-existing-1","isTrashed":false,"reason":"duplicate"}
            ]}
            """
            return (200, Data(json.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let dienst = PhoneAppleImportDienst(quelle: quelle, apiClient: OrteMockURLProtocol.client(host: host))
        let ergebnis = await dienst.pruefeKandidaten([kNeu, kDup, kCloud])

        #expect(ergebnis[0].status == .neu)
        #expect(ergebnis[0].sha1Hex == "sha-neu")
        #expect(ergebnis[1].status == .bereitsAufServer(assetId: "srv-existing-1"))
        #expect(ergebnis[2].status == .nurInICloud)
    }

    @Test("Upload erkennt iCloud-Duplikat vor Transfer, legt aber trotzdem ins Zielalbum")
    func iCloudDuplikatInsAlbum() async {
        let quelle = MockPhonePhotoAssetQuelle()
        let daten = Data("CLOUD-PHOTO-BYTES".utf8)
        let sha1 = MockPhonePhotoAssetQuelle.sha1Hex(of: daten)
        quelle.dateiInhalte["k-cloud"] = daten

        var kandidat = makeKandidat(id: "k-cloud")
        kandidat.status = .nurInICloud

        let mitschnitt = OrteMitschnitt()
        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            mitschnitt.merke(request, koerper)
            let path = request.url?.path ?? ""
            if path == "/api/assets/bulk-upload-check" {
                let json = """
                {"results":[{"id":"k-cloud","action":"reject","assetId":"srv-cloud-42","isTrashed":false,"reason":"duplicate"}]}
                """
                return (200, Data(json.utf8))
            }
            if path == "/api/albums/assets" {
                return (200, Data(#"[{"id":"srv-cloud-42","success":true}]"#.utf8))
            }
            return (500, Data())
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let dienst = PhoneAppleImportDienst(quelle: quelle, apiClient: OrteMockURLProtocol.client(host: host))
        let summary = await dienst.ladeKandidatenHoch([kandidat], targetAlbumId: "alb-1")

        #expect(summary.hochgeladen == 0)
        #expect(summary.duplikate == 1)
        #expect(summary.insAlbumHinzugefuegt == 1)
        #expect(summary.fehlgeschlagen == 0)

        let pfade = mitschnitt.alle.compactMap { $0.request.url?.path }
        #expect(!pfade.contains("/api/assets"))
        #expect(pfade.contains("/api/albums/assets"))
        if let albumCall = mitschnitt.alle.first(where: { $0.request.url?.path == "/api/albums/assets" }) {
            let json = OrteMockURLProtocol.json(albumCall.koerper)
            #expect((json["albumIds"] as? [String]) == ["alb-1"])
            #expect((json["assetIds"] as? [String]) == ["srv-cloud-42"])
        }

        // Export-Temp-Ordner wurde aufgeräumt
        for ordner in quelle.exportierteOrdner {
            #expect(!FileManager.default.fileExists(atPath: ordner.path()))
        }
        _ = sha1
    }

    @Test("Live Photo lädt zuerst das gepaarte Video hoch und verknüpft livePhotoVideoId")
    func livePhotoUploadUndCleanup() async {
        let quelle = MockPhonePhotoAssetQuelle()
        quelle.dateiInhalte["live-1"] = Data("LIVE-STILL".utf8)
        quelle.liveVideoInhalte["live-1"] = Data("LIVE-MOV".utf8)

        var kandidat = makeKandidat(id: "live-1", istLivePhoto: true)
        kandidat.status = .neu

        let mitschnitt = OrteMitschnitt()
        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            mitschnitt.merke(request, koerper)
            let path = request.url?.path ?? ""
            if path == "/api/assets/bulk-upload-check" {
                return (200, Data(#"{"results":[]}"#.utf8))
            }
            if path == "/api/assets" {
                let body = String(decoding: koerper, as: UTF8.self)
                if body.contains("LIVE-MOV") {
                    return (201, Data(#"{"id":"srv-live-vid","status":"created"}"#.utf8))
                }
                return (201, Data(#"{"id":"srv-live-img","status":"created"}"#.utf8))
            }
            if path == "/api/albums/assets" {
                return (200, Data(#"[{"id":"srv-live-img","success":true}]"#.utf8))
            }
            return (404, Data())
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let dienst = PhoneAppleImportDienst(quelle: quelle, apiClient: OrteMockURLProtocol.client(host: host))
        let summary = await dienst.ladeKandidatenHoch([kandidat], targetAlbumId: "alb-urlaub")

        #expect(summary.hochgeladen == 1)
        #expect(summary.insAlbumHinzugefuegt == 1)
        #expect(summary.fehlgeschlagen == 0)

        let assetUploads = mitschnitt.alle.filter { $0.request.url?.path == "/api/assets" }
        #expect(assetUploads.count == 2)

        let secondBody = String(decoding: assetUploads[1].koerper, as: UTF8.self)
        #expect(secondBody.contains("name=\"livePhotoVideoId\"\r\n\r\nsrv-live-vid"))

        for ordner in quelle.exportierteOrdner {
            #expect(!FileManager.default.fileExists(atPath: ordner.path()))
        }
    }

    @Test("Abbruch mitten im Upload stoppt sauber und meldet Teilergebnis")
    func abbruchMittenImUpload() async {
        let quelle = MockPhonePhotoAssetQuelle()
        quelle.verzoegerungVorExport = .milliseconds(80)
        var k1 = makeKandidat(id: "k1"); k1.status = .neu
        var k2 = makeKandidat(id: "k2"); k2.status = .neu
        var k3 = makeKandidat(id: "k3"); k3.status = .neu

        OrteMockURLProtocol.registriere(host: host) { request, _ in
            if request.url?.path == "/api/assets" {
                return (201, Data(#"{"id":"srv-ok","status":"created"}"#.utf8))
            }
            return (200, Data(#"{"results":[]}"#.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let dienst = PhoneAppleImportDienst(quelle: quelle, apiClient: OrteMockURLProtocol.client(host: host))
        let task = Task {
            await dienst.ladeKandidatenHoch([k1, k2, k3], targetAlbumId: nil)
        }
        try? await Task.sleep(for: .milliseconds(110))
        task.cancel()
        let summary = await task.value

        #expect(summary.abgebrochen)
        #expect(summary.hochgeladen < 3)
    }

    @Test("Stufe-1 Picker-Upload hasht, prüft Duplikate, lädt hoch und räumt Temp-Dateien auf")
    func stufe1PickerUpload() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "picker-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let neuURL = dir.appending(path: "neu.jpg")
        try Data("NEW-PICK".utf8).write(to: neuURL)
        let dupURL = dir.appending(path: "dup.jpg")
        try Data("DUP-PICK".utf8).write(to: dupURL)

        let q1 = PhonePickerDateiQuelle(
            id: "p1", dateiURL: neuURL, dateiname: "neu.jpg",
            erstellungsDatum: Date(), aenderungsDatum: Date(),
            cleanup: { try? FileManager.default.removeItem(at: neuURL) }
        )
        let q2 = PhonePickerDateiQuelle(
            id: "p2", dateiURL: dupURL, dateiname: "dup.jpg",
            erstellungsDatum: Date(), aenderungsDatum: Date(),
            cleanup: { try? FileManager.default.removeItem(at: dupURL) }
        )

        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            let path = request.url?.path ?? ""
            if path == "/api/assets/bulk-upload-check" {
                let json = OrteMockURLProtocol.json(koerper)
                let assets = json["assets"] as? [[String: Any]] ?? []
                if let first = assets.first, (first["id"] as? String) == "p2" {
                    return (200, Data(#"{"results":[{"id":"p2","action":"reject","assetId":"srv-p2","isTrashed":false}]}"#.utf8))
                }
                return (200, Data(#"{"results":[{"id":"p1","action":"accept"}]}"#.utf8))
            }
            if path == "/api/assets" {
                return (201, Data(#"{"id":"srv-p1","status":"created"}"#.utf8))
            }
            return (200, Data())
        }
        defer {
            OrteMockURLProtocol.entferne(host: host)
            try? FileManager.default.removeItem(at: dir)
        }

        let dienst = PhoneAppleImportDienst(apiClient: OrteMockURLProtocol.client(host: host))
        let summary = await dienst.ladePickerDateienHoch([q1, q2], targetAlbumId: nil)

        #expect(summary.hochgeladen == 1)
        #expect(summary.duplikate == 1)
        #expect(summary.fehlgeschlagen == 0)
        #expect(!FileManager.default.fileExists(atPath: neuURL.path()))
        #expect(!FileManager.default.fileExists(atPath: dupURL.path()))
    }

    // MARK: - 4. Modell & Statusleiste

    @Test("PhoneAppleImportModell wählt Neue + iCloud vor und blendet Gesicherte optional aus")
    @MainActor
    func modellAuswahlUndFilter() async {
        let suite = "PhoneAppleImportModellTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let quelle = MockPhonePhotoAssetQuelle()
        let kNeu = makeKandidat(id: "n1")
        let kDup = makeKandidat(id: "d1")
        let kCloud = makeKandidat(id: "c1")

        quelle.alben = [PhoneAppleAlbumInfo(id: "a1", titel: "Urlaub", anzahl: 3)]
        quelle.kandidatenByQuelle[.zeitraum(.tage14)] = [kNeu, kDup, kCloud]
        quelle.hashes = [
            "n1": .hash("h-n1"),
            "d1": .hash("h-d1"),
            "c1": .icloudFehler
        ]

        OrteMockURLProtocol.registriere(host: host) { _, _ in
            let json = """
            {"results":[
                {"id":"n1","action":"accept"},
                {"id":"d1","action":"reject","assetId":"srv-d1","isTrashed":false}
            ]}
            """
            return (200, Data(json.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let modell = PhoneAppleImportModell(photoQuelle: quelle, defaults: defaults)
        await modell.ladeUndPruefe(apiClient: OrteMockURLProtocol.client(host: host))

        #expect(modell.alben.count == 1)
        #expect(modell.anzahlNeu == 1)
        #expect(modell.anzahlICloud == 1)
        #expect(modell.anzahlBereitsAufServer == 1)
        #expect(modell.ausgewaehlt == Set(["n1", "c1"]))
        #expect(modell.sichtbareKandidaten.map(\.id) == ["n1", "c1"])

        modell.zeigeBereitsGesicherte = true
        #expect(modell.sichtbareKandidaten.map(\.id) == ["n1", "d1", "c1"])
    }

    @Test("PhoneStatusLeiste priorisiert Offline vor Upload vor Offline-Download")
    func statusLeistePrioritaet() {
        #expect(PhoneStatusLeiste.art(istOffline: true, laeuft: true, laedtHoch: true) == .offline)
        #expect(PhoneStatusLeiste.art(istOffline: false, laeuft: true, laedtHoch: true) == .hochladen)
        #expect(PhoneStatusLeiste.art(istOffline: false, laeuft: false, laedtHoch: true) == .hochladen)
        #expect(PhoneStatusLeiste.art(istOffline: false, laeuft: true, laedtHoch: false) == .laden)
        #expect(PhoneStatusLeiste.art(istOffline: false, laeuft: false, laedtHoch: false) == .keine)
    }

    @Test("PhoneThumbnailWiederholung wiederholt nur verbunden und maximal dreimal")
    func thumbnailWiederholungBegrenzt() {
        let verbunden = ConnectionState.connected(version: "3.2.0")
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 0, zustand: verbunden) == .milliseconds(1500))
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 1, zustand: verbunden) == .milliseconds(3500))
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 2, zustand: verbunden) == .milliseconds(7000))
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 3, zustand: verbunden) == nil)
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: -1, zustand: verbunden) == nil)

        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 0, zustand: .offline) == nil)
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 0, zustand: .disconnected) == nil)
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 0, zustand: .connecting) == nil)
        #expect(PhoneThumbnailWiederholung.naechstePause(versuch: 0, zustand: .error("Test")) == nil)
    }

    // MARK: - Helper

    private func makeKandidat(id: String, istLivePhoto: Bool = false) -> PhoneImportKandidat {
        PhoneImportKandidat(
            id: id,
            dateiname: "\(id).jpg",
            erstellungsDatum: Date(timeIntervalSince1970: 1_700_000_000),
            aenderungsDatum: Date(timeIntervalSince1970: 1_700_000_000),
            istVideo: false,
            dauerSekunden: 0,
            istLivePhoto: istLivePhoto,
            istFavorit: false,
            status: .wirdGeprueft,
            sha1Hex: nil
        )
    }
}
