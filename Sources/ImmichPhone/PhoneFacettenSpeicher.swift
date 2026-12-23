import Foundation

/// Ein gespeicherter Facetten-Eintrag (Städte, Jahre, Personen, Trefferzahl) für
/// eine konkrete ``PhoneSuchAuswahl``.
struct PhoneFacettenEintrag: Codable, Sendable, Equatable {
    var auswahl: PhoneSuchAuswahl
    var treffer: Int
    var staedte: [PhoneOrtsChip]?
    var jahre: [PhoneOrtsChip]?
    var personen: [PhoneOrtsChip]?
    var aktualisiertAm: Date
}

private struct PhoneFacettenDatei: Codable, Sendable {
    static let aktuelleVersion = 1

    var version: Int = PhoneFacettenDatei.aktuelleVersion
    var basis: String
    var geteilteAlben: [String]?
    var eintraege: [PhoneFacettenEintrag]
}

/// Persistenter LRU-Cache (`entdecken_facetten.json`) für Facetten-Chips.
/// Begrenzt auf ``maxEintraege``, bleibt damit deutlich unter 1 MB.
struct PhoneFacettenSpeicher: Sendable {
    static let maxEintraege = 150

    let datei: URL

    static var standard: PhoneFacettenSpeicher {
        PhoneFacettenSpeicher(datei: AppEnvironment.supportDirectory.appending(path: "entdecken_facetten.json"))
    }

    func laden(basis: URL, geteilteAlben: [String] = PhoneGeteilteAlben.aktuell) -> [PhoneSuchAuswahl: PhoneFacettenEintrag] {
        guard let data = try? Data(contentsOf: datei) else { return [:] }
        let inhalt: PhoneFacettenDatei
        do {
            inhalt = try JSONDecoder().decode(PhoneFacettenDatei.self, from: data)
        } catch {
            AppLogger.cache.error("Facetten-Cache nicht lesbar, wird neu aufgebaut: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
        guard inhalt.version == PhoneFacettenDatei.aktuelleVersion,
              inhalt.basis == basis.absoluteString,
              (inhalt.geteilteAlben ?? []) == geteilteAlben
        else { return [:] }
        var map: [PhoneSuchAuswahl: PhoneFacettenEintrag] = [:]
        map.reserveCapacity(inhalt.eintraege.count)
        for eintrag in inhalt.eintraege {
            map[eintrag.auswahl] = eintrag
        }
        return map
    }

    func speichern(
        _ eintraege: [PhoneSuchAuswahl: PhoneFacettenEintrag],
        basis: URL,
        geteilteAlben: [String] = PhoneGeteilteAlben.aktuell
    ) {
        let begrenzt = Self.begrenzen(eintraege, max: Self.maxEintraege)
        let inhalt = PhoneFacettenDatei(
            basis: basis.absoluteString,
            geteilteAlben: geteilteAlben,
            eintraege: begrenzt
        )
        do {
            try JSONEncoder().encode(inhalt).write(to: datei, options: .atomic)
        } catch {
            AppLogger.cache.error("Facetten-Cache nicht gespeichert: \(error.localizedDescription, privacy: .public)")
        }
    }

    func loeschen() {
        try? FileManager.default.removeItem(at: datei)
    }

    static func begrenzen(
        _ eintraege: [PhoneSuchAuswahl: PhoneFacettenEintrag],
        max: Int = maxEintraege
    ) -> [PhoneFacettenEintrag] {
        guard max > 0 else { return [] }
        if eintraege.count <= max {
            return eintraege.values.sorted { $0.aktualisiertAm > $1.aktualisiertAm }
        }
        return Array(
            eintraege.values
                .sorted { $0.aktualisiertAm > $1.aktualisiertAm }
                .prefix(max)
        )
    }
}
