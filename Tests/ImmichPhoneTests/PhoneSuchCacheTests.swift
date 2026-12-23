import Foundation
import Testing
@testable import ImmichPhone

private func tempDatei(_ praefix: String, endung: String = "json") -> URL {
    FileManager.default.temporaryDirectory.appending(path: "\(praefix)-\(UUID().uuidString).\(endung)")
}

private func testAsset(
    id: String,
    land: String? = "Japan",
    stadt: String? = "Tokyo",
    region: String? = "Tokyo",
    localDateTime: String = "2023-05-10T12:00:00.000Z",
    typ: AssetType = .image,
    favorit: Bool = false,
    rating: Int? = nil,
    personen: [(id: String, name: String, hidden: Bool)] = [],
    isTrashed: Bool = false,
    isArchived: Bool = false,
    visibility: AssetVisibility? = .timeline
) -> Asset {
    Asset(
        id: id,
        type: typ,
        originalFileName: "\(id).jpg",
        fileCreatedAt: localDateTime,
        fileModifiedAt: localDateTime,
        localDateTime: localDateTime,
        isFavorite: favorit,
        isArchived: isArchived,
        isTrashed: isTrashed,
        exifInfo: ExifInfo(
            make: nil, model: nil, exifImageWidth: nil, exifImageHeight: nil,
            fileSizeInByte: nil, city: stadt, state: region, country: land,
            latitude: nil, longitude: nil, focalLength: nil, fNumber: nil,
            iso: nil, exposureTime: nil, lensModel: nil, rating: rating
        ),
        people: personen.map {
            Person(id: $0.id, name: $0.name, birthDate: nil, thumbnailPath: nil, isHidden: $0.hidden, isFavorite: nil, assetCount: nil)
        },
        visibility: visibility
    )
}

@Suite("PhoneEinstiegeSpeicher")
struct PhoneEinstiegeSpeicherTests {

    @Test("Roundtrip, Server-Isolation, Frische und Löschen")
    func roundtrip() {
        let datei = tempDatei("einstiege")
        defer { try? FileManager.default.removeItem(at: datei) }
        let speicher = PhoneEinstiegeSpeicher(datei: datei)
        let serverA = URL(string: "https://server-a.example")!
        let serverB = URL(string: "https://server-b.example")!
        let jetzt = Date(timeIntervalSince1970: 1_800_000_000)

        let snap = PhoneEinstiegeSnapshot(
            basis: serverA.absoluteString,
            personen: [Person(id: "p1", name: "Anna", birthDate: nil, thumbnailPath: nil, isHidden: false, isFavorite: false, assetCount: 12)],
            jahre: [2026, 2025],
            aktualisiertAm: jetzt,
            geteilteAlben: ["alb1"]
        )
        speicher.speichern(snap)

        let geladen = speicher.laden(basis: serverA)
        #expect(geladen == snap)
        #expect(geladen?.istFrisch(jetzt: jetzt.addingTimeInterval(60)) == true)
        #expect(geladen?.istFrisch(jetzt: jetzt.addingTimeInterval(600)) == false)
        #expect(geladen?.passt(zuGeteiltenAlben: ["alb1"]) == true)
        #expect(geladen?.passt(zuGeteiltenAlben: []) == false)
        #expect(speicher.laden(basis: serverB) == nil)

        speicher.loeschen()
        #expect(speicher.laden(basis: serverA) == nil)
    }
}

@Suite("PhoneFacettenSpeicher")
struct PhoneFacettenSpeicherTests {

    @Test("LRU-Begrenzung hält genau die 150 jüngsten Einträge")
    func lruBegrenzung() {
        let datei = tempDatei("facetten")
        defer { try? FileManager.default.removeItem(at: datei) }
        let speicher = PhoneFacettenSpeicher(datei: datei)
        let server = URL(string: "https://facetten-lru.example")!
        let basis = Date(timeIntervalSince1970: 1_800_000_000)

        var map: [PhoneSuchAuswahl: PhoneFacettenEintrag] = [:]
        for i in 0..<200 {
            let auswahl = PhoneSuchAuswahl.jahr(1900 + i)
            map[auswahl] = PhoneFacettenEintrag(
                auswahl: auswahl,
                treffer: i,
                staedte: [],
                jahre: [],
                personen: [],
                aktualisiertAm: basis.addingTimeInterval(Double(i))
            )
        }
        speicher.speichern(map, basis: server, geteilteAlben: [])

        let geladen = speicher.laden(basis: server, geteilteAlben: [])
        #expect(geladen.count == PhoneFacettenSpeicher.maxEintraege)
        #expect(geladen[.jahr(2099)] != nil)
        #expect(geladen[.jahr(1950)] != nil)
        #expect(geladen[.jahr(1949)] == nil)
        #expect(geladen[.jahr(1900)] == nil)

        // Andere geteilte Alben verwerfen den Cache.
        #expect(speicher.laden(basis: server, geteilteAlben: ["neu"]).isEmpty)
        speicher.loeschen()
        #expect(speicher.laden(basis: server, geteilteAlben: []).isEmpty)
    }
}

@Suite("PhoneOrtsFacetten Cache & Suchindex", .serialized)
@MainActor
struct PhoneOrtsFacettenCacheTests {

    private let host = "facetten-smart-cache.test"
    private let japan = PhoneOrtsLand(name: "Japan", anzahl: 42, zuletzt: nil, titelbildId: nil, staedte: ["Tokyo", "Kyoto"], regionen: [])

    @Test("Smart Freshness überspringt Städte/Jahre/Personen bei unveränderter Trefferzahl")
    func smartFreshness() async {
        let datei = tempDatei("smart-facetten")
        defer { try? FileManager.default.removeItem(at: datei) }
        let speicher = PhoneFacettenSpeicher(datei: datei)
        var trefferStand = 42
        let mitschnitt = OrteMitschnitt()

        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            mitschnitt.merke(request, koerper)
            let json = OrteMockURLProtocol.json(koerper)
            let filter = json["filter"] as? [String: Any] ?? [:]
            switch request.url?.path {
            case "/api/search/statistics":
                let stadt = (filter["city"] as? [String: Any])?["eq"] as? String
                let von = (filter["takenAt"] as? [String: Any])?["gte"] as? String
                if stadt == nil && von == nil {
                    return (200, Data(#"{"total":\#(trefferStand)}"#.utf8))
                }
                return (200, Data(#"{"total":10}"#.utf8))
            case "/api/search/metadata":
                if json["withPeople"] as? Bool == true {
                    return (200, OrteMockURLProtocol.seiteJSON([
                        OrteMockURLProtocol.assetJSON(id: "a1", localDateTime: "2023-05-02T10:00:00.000Z", people: [("p1", "Clara", false)]),
                    ]))
                }
                return (200, OrteMockURLProtocol.seiteJSON([
                    OrteMockURLProtocol.assetJSON(id: "g1", localDateTime: "2023-05-02T10:00:00.000Z"),
                ]))
            default:
                return (404, Data())
            }
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let client = OrteMockURLProtocol.client(host: host)

        // 1. Lauf: befüllt den Cache vollständig.
        let f1 = PhoneOrtsFacetten(speicher: speicher)
        f1.bereiteServerVor(client.baseURL)
        await f1.laden(fuer: .land("Japan"), katalogLand: japan, gespeicherteStaedte: nil, apiClient: client)
        let peopleCallsNach1 = mitschnitt.alle.filter { OrteMockURLProtocol.json($0.koerper)["withPeople"] as? Bool == true }.count
        let statsCallsNach1 = mitschnitt.alle.filter { $0.request.url?.path == "/api/search/statistics" }.count
        #expect(peopleCallsNach1 == 1)
        #expect(statsCallsNach1 > 1)

        // 2. Lauf (neue Instanz, gleiche Trefferzahl): nur 1× /api/search/statistics, 0× withPeople!
        let f2 = PhoneOrtsFacetten(speicher: speicher)
        f2.bereiteServerVor(client.baseURL)
        await f2.laden(fuer: .land("Japan"), katalogLand: japan, gespeicherteStaedte: nil, apiClient: client)
        let peopleCallsNach2 = mitschnitt.alle.filter { OrteMockURLProtocol.json($0.koerper)["withPeople"] as? Bool == true }.count
        let statsCallsNach2 = mitschnitt.alle.filter { $0.request.url?.path == "/api/search/statistics" }.count
        #expect(peopleCallsNach2 == 1)
        #expect(statsCallsNach2 == statsCallsNach1 + 1)
        #expect(f2.personen == .bereit([PhoneOrtsChip(id: "p1", titel: "Clara", anzahl: 1)]))

        // 3. Lauf (Trefferzahl geändert): invalidiert und lädt frisch.
        trefferStand = 45
        let f3 = PhoneOrtsFacetten(speicher: speicher)
        f3.bereiteServerVor(client.baseURL)
        await f3.laden(fuer: .land("Japan"), katalogLand: japan, gespeicherteStaedte: nil, apiClient: client)
        let peopleCallsNach3 = mitschnitt.alle.filter { OrteMockURLProtocol.json($0.koerper)["withPeople"] as? Bool == true }.count
        #expect(peopleCallsNach3 == 2)
        #expect(f3.treffer == 45)
    }

    @Test("Stufe 2 lokaler Suchindex liefert Facetten ohne einzige Netzanfrage")
    func lokalerIndexOhneNetz() async {
        let mitschnitt = OrteMitschnitt()
        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            mitschnitt.merke(request, koerper)
            return (500, Data())
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let client = OrteMockURLProtocol.client(host: host)
        let index = PhoneSuchIndex.bauen(
            aus: [
                testAsset(id: "a1", land: "Japan", stadt: "Tokyo", localDateTime: "2023-05-01T10:00:00.000Z", personen: [("p1", "Clara", false)]),
                testAsset(id: "a2", land: "Japan", stadt: "Kyoto", localDateTime: "2024-06-01T10:00:00.000Z", personen: [("p1", "Clara", false), ("p2", "Ben", false)]),
            ],
            basis: client.baseURL.absoluteString,
            geteilteAlben: []
        )

        let facetten = PhoneOrtsFacetten(speicher: PhoneFacettenSpeicher(datei: tempDatei("unused")))
        let zurueck = await facetten.laden(
            fuer: PhoneSuchAuswahl.stadt("Tokyo", in: "Japan"),
            katalogLand: japan,
            gespeicherteStaedte: nil,
            apiClient: client,
            lokalerIndex: index
        )
        #expect(mitschnitt.alle.isEmpty)
        #expect(zurueck == nil)
        #expect(facetten.treffer == 1)
        #expect(facetten.staedte.map(\.id) == ["Kyoto", "Tokyo"])
        #expect(facetten.jahre.map(\.titel) == ["2023"])
        #expect(facetten.personen == .bereit([PhoneOrtsChip(id: "p1", titel: "Clara", anzahl: 1)]))
    }
}

@Suite("PhoneSuchIndex & Speicher")
struct PhoneSuchIndexTests {

    @Test("Facetten, Filter, Ausschlüsse und unterstuetzt()")
    func facettenUndFilter() {
        let index = PhoneSuchIndex.bauen(
            aus: [
                testAsset(id: "1", land: "Japan", stadt: "Tokyo", localDateTime: "2023-05-01T10:00:00.000Z", typ: .image, favorit: true, rating: 5,
                          personen: [("p1", "Anna", false), ("p1", "Anna", false), ("p2", "", false), ("p3", "Geheim", true)]),
                testAsset(id: "2", land: "Japan", stadt: "Kyoto", localDateTime: "2024-01-01T10:00:00.000Z", typ: .video, favorit: false, rating: nil,
                          personen: [("p1", "Anna", false), ("p4", "Ben", false)]),
                testAsset(id: "3", land: "Germany", stadt: "Hamburg", localDateTime: "2024-08-01T10:00:00.000Z", typ: .image, favorit: true, rating: nil,
                          personen: [("p4", "Ben", false)]),
            ],
            basis: "https://index.example",
            geteilteAlben: []
        )

        #expect(index.unterstuetzt(.land("Japan")))
        #expect(!index.unterstuetzt(PhoneSuchAuswahl.leer.mitFreitext("Strand")))
        #expect(!index.unterstuetzt(PhoneSuchAuswahl.leer.mitZeitraum(.init(von: nil, bis: nil, label: "x"))))
        #expect(!index.unterstuetzt(PhoneSuchAuswahl.leer.mitTyp(.audio)))

        // Japan + Favorit
        let favJapan = index.facetten(fuer: PhoneSuchAuswahl.land("Japan").mitFavoriten(true))
        #expect(favJapan.treffer == 1)
        #expect(favJapan.staedte == [PhoneOrtsChip(id: "Tokyo", titel: "Tokyo", anzahl: 1)])
        #expect(favJapan.personen == [PhoneOrtsChip(id: "p1", titel: "Anna", anzahl: 1)])

        // Japan + Video + Unbewertet
        let videoUnbewertet = index.facetten(fuer: PhoneSuchAuswahl.land("Japan").mitTyp(.video).mitUnbewertet(true))
        #expect(videoUnbewertet.treffer == 1)
        #expect(videoUnbewertet.personen.map(\.id) == ["p1", "p4"])

        // Multi-Person AND (Anna + Ben)
        let beide = index.facetten(fuer: PhoneSuchAuswahl.person("p1").mitPerson("p4"))
        #expect(beide.treffer == 1)
        #expect(beide.staedte.map(\.id) == ["Kyoto"])

        // Unbekannte Stadt: treffer 0, aber bestehende Städte in Japan bleiben sichtbar.
        let unbekannteStadt = index.facetten(fuer: PhoneSuchAuswahl.stadt("Atlantis", in: "Japan"))
        #expect(unbekannteStadt.treffer == 0)
        #expect(unbekannteStadt.staedte.count == 2)
    }

    @Test("Inkrementelles Zusammenführen aktualisiert, benennt um, ergänzt und entfernt")
    func zusammenfuehren() {
        let basis = PhoneSuchIndex.bauen(
            aus: [
                testAsset(id: "1", land: "Japan", stadt: "Tokyo", personen: [("p1", "Anna", false)]),
                testAsset(id: "2", land: "Japan", stadt: "Osaka", personen: [("p2", "Tom", false)]),
            ],
            basis: "https://index.example",
            geteilteAlben: []
        )

        let neu = basis.zusammengefuehrt(
            aktualisierte: [
                testAsset(id: "1", land: "Japan", stadt: "Kyoto", personen: [("p1", "Anna-Marie", false)]),
                testAsset(id: "3", land: "Japan", stadt: "Tokyo", personen: [("p1", "Anna-Marie", false)]),
            ],
            entfernteIds: ["2"]
        )

        #expect(neu.anzahl == 2)
        let erg = neu.facetten(fuer: .land("Japan"))
        #expect(erg.treffer == 2)
        #expect(erg.staedte.map(\.id) == ["Kyoto", "Tokyo"])
        #expect(erg.personen == [PhoneOrtsChip(id: "p1", titel: "Anna-Marie", anzahl: 2)])
    }

    @Test("Aufbau: Vollaufbau und inkrementelles updatedAt-Delta")
    func aufbauUndDelta() async throws {
        let host = "suchindex-aufbau.test"
        let mitschnitt = OrteMitschnitt()
        var deltaModus = false

        OrteMockURLProtocol.registriere(host: host) { request, koerper in
            mitschnitt.merke(request, koerper)
            let json = OrteMockURLProtocol.json(koerper)
            let filter = json["filter"] as? [String: Any] ?? [:]
            if request.url?.path == "/api/search/statistics" {
                return (200, Data(#"{"total":2}"#.utf8))
            }
            if deltaModus {
                #expect((filter["updatedAt"] as? [String: Any])?["gte"] != nil)
                return (200, Data(#"""
                {"assets":{"items":[
                  {"id":"2","type":"IMAGE","originalFileName":"2.jpg","fileCreatedAt":"2023-05-02T10:00:00.000Z","fileModifiedAt":"2023-05-02T10:00:00.000Z","isFavorite":false,"isTrashed":true,"visibility":"timeline"},
                  {"id":"3","type":"IMAGE","originalFileName":"3.jpg","fileCreatedAt":"2024-06-02T10:00:00.000Z","fileModifiedAt":"2024-06-02T10:00:00.000Z","localDateTime":"2024-06-02T10:00:00.000Z","isFavorite":false,"visibility":"timeline","exifInfo":{"country":"Japan","city":"Sapporo"},"people":[{"id":"p1","name":"Clara","isHidden":false}]}
                ],"nextCursor":null}}
                """#.utf8))
            }
            return (200, Data(#"""
            {"assets":{"items":[
              {"id":"1","type":"IMAGE","originalFileName":"1.jpg","fileCreatedAt":"2023-05-01T10:00:00.000Z","fileModifiedAt":"2023-05-01T10:00:00.000Z","localDateTime":"2023-05-01T10:00:00.000Z","isFavorite":false,"visibility":"timeline","exifInfo":{"country":"Japan","city":"Tokyo"},"people":[{"id":"p1","name":"Clara","isHidden":false}]},
              {"id":"2","type":"IMAGE","originalFileName":"2.jpg","fileCreatedAt":"2023-05-02T10:00:00.000Z","fileModifiedAt":"2023-05-02T10:00:00.000Z","localDateTime":"2023-05-02T10:00:00.000Z","isFavorite":false,"visibility":"timeline","exifInfo":{"country":"Japan","city":"Kyoto"},"people":[]}
            ],"nextCursor":null}}
            """#.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let client = OrteMockURLProtocol.client(host: host)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let voll = try await PhoneSuchIndexAufbau.aufbauen(apiClient: client, vorher: nil, geteilteAlben: [], jetzt: t0)
        #expect(voll.anzahl == 2)

        deltaModus = true
        let delta = try await PhoneSuchIndexAufbau.aufbauen(apiClient: client, vorher: voll, geteilteAlben: [], jetzt: t0.addingTimeInterval(3600))
        #expect(delta.anzahl == 2)
        #expect(delta.facetten(fuer: .land("Japan")).staedte.map(\.id) == ["Sapporo", "Tokyo"])
    }

    @Test("LZFSE Roundtrip und 10 000-Einträge Performance")
    func zehntausendPerformance() throws {
        let datei = tempDatei("suchindex-10k", endung: "lzfse")
        defer { try? FileManager.default.removeItem(at: datei) }
        let speicher = PhoneSuchIndexSpeicher(datei: datei)

        let laender = ["Japan", "Germany", "Italy", "France", "USA"]
        let staedte = (0..<40).map { "City\($0)" }
        let personenPool = (0..<30).map { ("p\($0)", "Person \($0)", false) }
        var assets: [Asset] = []
        assets.reserveCapacity(10_000)
        for i in 0..<10_000 {
            let p1 = personenPool[i % personenPool.count]
            let p2 = personenPool[(i * 7 + 3) % personenPool.count]
            assets.append(testAsset(
                id: "asset-\(i)",
                land: laender[i % laender.count],
                stadt: staedte[i % staedte.count],
                localDateTime: "\(2015 + (i % 12))-06-15T10:00:00.000Z",
                typ: i % 10 == 0 ? .video : .image,
                favorit: i % 15 == 0,
                personen: i % 3 == 0 ? [p1, p2] : [p1]
            ))
        }

        let server = URL(string: "https://perf.example")!
        let buildStart = CFAbsoluteTimeGetCurrent()
        let index = PhoneSuchIndex.bauen(aus: assets, basis: server.absoluteString, geteilteAlben: [])
        let buildMs = (CFAbsoluteTimeGetCurrent() - buildStart) * 1000

        let saveStart = CFAbsoluteTimeGetCurrent()
        try speicher.speichern(index)
        let saveMs = (CFAbsoluteTimeGetCurrent() - saveStart) * 1000
        let groesse = speicher.dateiGroesseBytes() ?? 0

        let loadStart = CFAbsoluteTimeGetCurrent()
        let geladen = speicher.laden(basis: server)
        let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000

        #expect(geladen == index)
        #expect(speicher.laden(basis: URL(string: "https://other.example")!) == nil)

        let queryStart = CFAbsoluteTimeGetCurrent()
        let erg = index.facetten(fuer: .land("Japan"))
        let queryMs = (CFAbsoluteTimeGetCurrent() - queryStart) * 1000

        print(String(
            format: "PhoneSuchIndex 10k: build=%.1fms save=%.1fms load=%.1fms query=%.2fms lzfse=%lldB treffer=%d",
            buildMs, saveMs, loadMs, queryMs, groesse, erg.treffer
        ))
        #expect(erg.treffer == 2_000)
        #expect(groesse > 0 && groesse < 500_000)
        #expect(queryMs < 50)
    }
}

@Suite("PhoneOrtsModell Stage 1 & 2 Integration", .serialized)
@MainActor
struct PhoneOrtsModellCacheIntegrationTests {

    private let host = "modell-cache-int.test"

    @Test("erscheintUndLadeEinstiege nutzt gecachte Einstiege und leere() räumt alle Caches")
    func modellCachesUndLeeren() async {
        let katalogDatei = tempDatei("m-katalog")
        let einstiegeDatei = tempDatei("m-einstiege")
        let facettenDatei = tempDatei("m-facetten")
        let indexDatei = tempDatei("m-index", endung: "lzfse")
        let suiteName = "PhoneOrtsModellCacheInt-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            try? FileManager.default.removeItem(at: katalogDatei)
            try? FileManager.default.removeItem(at: einstiegeDatei)
            try? FileManager.default.removeItem(at: facettenDatei)
            try? FileManager.default.removeItem(at: indexDatei)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let server = URL(string: "https://\(host)")!
        let einstiegeSpeicher = PhoneEinstiegeSpeicher(datei: einstiegeDatei)
        let katalogSpeicher = PhoneOrtsKatalogSpeicher(datei: katalogDatei)
        let facettenSpeicher = PhoneFacettenSpeicher(datei: facettenDatei)
        let indexSpeicher = PhoneSuchIndexSpeicher(datei: indexDatei)

        let jetzt = Date()
        einstiegeSpeicher.speichern(PhoneEinstiegeSnapshot(
            basis: server.absoluteString,
            personen: [Person(id: "p1", name: "Anna", birthDate: nil, thumbnailPath: nil, isHidden: false, isFavorite: false, assetCount: 5)],
            jahre: [2025, 2024],
            aktualisiertAm: jetzt,
            geteilteAlben: []
        ))
        try? katalogSpeicher.speichern(PhoneOrtsKatalog(
            basis: server.absoluteString,
            laender: [PhoneOrtsLand(name: "Japan", anzahl: 10, zuletzt: "2025-01-01T00:00:00.000Z", titelbildId: "a1", staedte: ["Tokyo"], regionen: [])],
            aufgebautAm: jetzt,
            geteilteAlben: []
        ))
        facettenSpeicher.speichern([
            .land("Japan"): PhoneFacettenEintrag(auswahl: .land("Japan"), treffer: 10, staedte: [], jahre: [], personen: [], aktualisiertAm: jetzt)
        ], basis: server, geteilteAlben: [])
        try? indexSpeicher.speichern(PhoneSuchIndex.bauen(aus: [testAsset(id: "a1")], basis: server.absoluteString, geteilteAlben: []))

        let mitschnitt = OrteMitschnitt()
        OrteMockURLProtocol.registriere(host: host) { r, k in
            mitschnitt.merke(r, k)
            return (200, Data(#"{"total":0}"#.utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let modell = PhoneOrtsModell(
            speicher: katalogSpeicher,
            einstiegeSpeicher: einstiegeSpeicher,
            facettenSpeicher: facettenSpeicher,
            suchIndexSpeicher: indexSpeicher,
            defaults: defaults
        )
        await modell.erscheintUndLadeEinstiege(
            apiClient: OrteMockURLProtocol.client(host: host),
            offline: false,
            personenErlaubt: true,
            jetzt: jetzt
        )

        #expect(modell.personen.map(\.name) == ["Anna"])
        #expect(modell.jahre == [2025, 2024])
        #expect(!mitschnitt.alle.contains { $0.request.url?.path == "/api/people" })

        modell.leere()
        #expect(einstiegeSpeicher.laden(basis: server) == nil)
        #expect(facettenSpeicher.laden(basis: server, geteilteAlben: []).isEmpty)
        #expect(indexSpeicher.laden(basis: server) == nil)
    }
}
