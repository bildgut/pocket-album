import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneSuchIndexUndCacheEdge")
struct PhoneSuchIndexUndCacheEdgeTests {

    private func makeAsset(id: String, city: String? = "Hamburg", country: String? = "Germany", year: Int = 2026) -> Asset {
        let iso = "\(year)-05-12T12:00:00.000Z"
        return Asset(
            id: id,
            type: .image,
            originalFileName: "\(id).jpg",
            fileCreatedAt: iso,
            fileModifiedAt: iso,
            localDateTime: iso,
            isFavorite: false,
            isArchived: false,
            isTrashed: false,
            exifInfo: ExifInfo(
                make: nil, model: nil, exifImageWidth: nil, exifImageHeight: nil,
                fileSizeInByte: nil, city: city, state: nil, country: country,
                latitude: nil, longitude: nil, focalLength: nil, fNumber: nil,
                iso: nil, exposureTime: nil, lensModel: nil, rating: nil
            ),
            people: [],
            visibility: .timeline
        )
    }

    @Test("PhoneSuchIndex: genaue Grenzen für istFrisch (6 h), kannDelta (24 h) und geteilte Alben")
    func indexFreshnessAndDeltaBoundaries() {
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let index = PhoneSuchIndex.bauen(
            aus: [makeAsset(id: "a1")],
            basis: "https://server.local",
            geteilteAlben: ["alb-1"],
            aufgebautAm: start,
            letzterDeltaStand: start
        )

        #expect(index.istFrisch(jetzt: start.addingTimeInterval(PhoneSuchIndex.maxAlter - 1)))
        #expect(!index.istFrisch(jetzt: start.addingTimeInterval(PhoneSuchIndex.maxAlter)))

        #expect(index.kannDelta(jetzt: start.addingTimeInterval(PhoneSuchIndex.deltaMaxAlter - 1), geteilteAlben: ["alb-1"]))
        #expect(!index.kannDelta(jetzt: start.addingTimeInterval(PhoneSuchIndex.deltaMaxAlter), geteilteAlben: ["alb-1"]))
        #expect(!index.kannDelta(jetzt: start.addingTimeInterval(60), geteilteAlben: ["alb-2"]))
        #expect(!index.kannDelta(jetzt: start.addingTimeInterval(-10), geteilteAlben: ["alb-1"]))
    }

    @Test("PhoneSuchIndex: unterstuetzt lehnt Freitext und freie Zeiträume ab")
    func indexSupportedFilters() {
        let index = PhoneSuchIndex.bauen(
            aus: [],
            basis: "https://server.local",
            geteilteAlben: []
        )

        let textAuswahl = PhoneSuchAuswahl.leer.mitFreitext("Strand")
        #expect(!index.unterstuetzt(textAuswahl))

        let zeitraumAuswahl = PhoneSuchAuswahl.leer.mitZeitraum(
            PhoneSuchAuswahl.Zeitraum(
                von: Date(timeIntervalSince1970: 1_767_225_600),
                bis: Date(timeIntervalSince1970: 1_769_904_000),
                label: "Januar 2026"
            )
        )
        #expect(!index.unterstuetzt(zeitraumAuswahl))

        #expect(index.unterstuetzt(.land("Germany")))
    }

    @Test("PhoneSuchIndex: zusammengefuehrt mit reinem Löschen entfernt Assets sauber")
    func indexMergeDeleteOnly() {
        let base = PhoneSuchIndex.bauen(
            aus: [makeAsset(id: "keep"), makeAsset(id: "drop")],
            basis: "https://server.local",
            geteilteAlben: []
        )
        let merged = base.zusammengefuehrt(aktualisierte: [], entfernteIds: ["drop"])
        #expect(merged.anzahl == 1)
        #expect(merged.assetIds == ["keep"])
    }

    @Test("PhoneSuchIndexSpeicher verwirft korruptes LZFSE, falsche Version und falschen Host")
    func suchIndexStoreEdgeCases() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SuchIdxStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("idx.lzfse")
        let speicher = PhoneSuchIndexSpeicher(datei: fileURL)
        let basis = URL(string: "https://server.local")!

        // Korrupte Bytes
        try Data("nicht-lzfse".utf8).write(to: fileURL)
        #expect(speicher.laden(basis: basis) == nil)

        // Gültig speichern & Größe prüfen
        let valid = PhoneSuchIndex.bauen(aus: [makeAsset(id: "x1")], basis: basis.absoluteString, geteilteAlben: [])
        try speicher.speichern(valid)
        #expect((speicher.dateiGroesseBytes() ?? 0) > 0)
        #expect(speicher.laden(basis: basis)?.anzahl == 1)
        #expect(speicher.laden(basis: URL(string: "https://other.local")!) == nil)

        // Falsche Version
        var wrongVersion = valid
        wrongVersion.version = 999
        try speicher.speichern(wrongVersion)
        #expect(speicher.laden(basis: basis) == nil)

        speicher.loeschen()
        #expect(speicher.dateiGroesseBytes() == nil)
    }

    @Test("PhoneFacettenSpeicher verwirft korruptes JSON, Host- und Shared-Album-Abweichung")
    func facettenStoreEdgeCases() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FacetStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("facets.json")
        let speicher = PhoneFacettenSpeicher(datei: fileURL)
        let basis = URL(string: "https://server.local")!

        try Data("{broken".utf8).write(to: fileURL)
        #expect(speicher.laden(basis: basis, geteilteAlben: []).isEmpty)

        let entry = PhoneFacettenEintrag(
            auswahl: .land("Germany"),
            treffer: 12,
            staedte: [],
            jahre: [],
            personen: [],
            aktualisiertAm: Date()
        )
        speicher.speichern([.land("Germany"): entry], basis: basis, geteilteAlben: ["s1"])
        #expect(speicher.laden(basis: basis, geteilteAlben: ["s1"]).count == 1)
        #expect(speicher.laden(basis: basis, geteilteAlben: ["s2"]).isEmpty)
        #expect(speicher.laden(basis: URL(string: "https://other.local")!, geteilteAlben: ["s1"]).isEmpty)

        speicher.loeschen()
        #expect(speicher.laden(basis: basis, geteilteAlben: ["s1"]).isEmpty)
    }

    @Test("PhoneOrtsKatalogSpeicher verwirft korruptes JSON und fremde Server-URL")
    func ortsKatalogStoreEdgeCases() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("KatalogStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("katalog.json")
        let speicher = PhoneOrtsKatalogSpeicher(datei: fileURL)
        let basis = URL(string: "https://server.local")!

        try Data("kaputt".utf8).write(to: fileURL)
        #expect(speicher.laden(basis: basis) == nil)

        let katalog = PhoneOrtsKatalog(
            basis: basis.absoluteString,
            laender: [],
            aufgebautAm: Date(),
            staedteAnzahlen: [:],
            geteilteAlben: []
        )
        try speicher.speichern(katalog)
        #expect(speicher.laden(basis: basis) != nil)
        #expect(speicher.laden(basis: URL(string: "https://other.local")!) == nil)

        speicher.loeschen()
        #expect(speicher.laden(basis: basis) == nil)
    }

    @Test("PhoneSuchIndexAufbau propagiert Serverfehler statt einen leeren Index zu liefern")
    func suchIndexAufbauPropagatesHTTPError() async {
        let host = "suchindex-err.local"
        OrteMockURLProtocol.registriere(host: host) { _, _ in
            (500, Data("{\"message\":\"boom\"}".utf8))
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let client = OrteMockURLProtocol.client(host: host)
        await #expect(throws: (any Error).self) {
            _ = try await PhoneSuchIndexAufbau.aufbauen(apiClient: client, vorher: nil, geteilteAlben: [])
        }
    }
}
