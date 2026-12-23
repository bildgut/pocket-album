import Foundation

/// Kompakter, string-internierter, spaltenorientierter Suchindex (Stufe 2, opt-in).
/// Erlaubt lokale Facettenberechnung (Städte, Jahre, Personen, Trefferzahl) in
/// wenigen Millisekunden für beliebige Filterkombinationen — auch > 2 000 Treffer
/// und ohne Netzverbindung.
struct PhoneSuchIndex: Codable, Sendable, Equatable {
    static let aktuelleVersion = 1
    static let aktivKey = "entdecken.lokalerSuchIndex"
    /// Älter als 6 h → im Hintergrund inkrementell auffrischen.
    static let maxAlter: TimeInterval = 6 * 3600
    /// Älter als 24 h → sicherheitshalber Vollaufbau statt Delta.
    static let deltaMaxAlter: TimeInterval = 24 * 3600

    private static let flagFavorit: UInt8 = 1 << 0
    private static let flagVideo: UInt8 = 1 << 1
    private static let flagUnbewertet: UInt8 = 1 << 2

    struct FacettenErgebnis: Sendable, Equatable {
        let treffer: Int
        let staedte: [PhoneOrtsChip]
        let jahre: [PhoneOrtsChip]
        let personen: [PhoneOrtsChip]
    }

    struct RohEintrag: Sendable {
        let id: String
        let land: String?
        let stadt: String?
        let region: String?
        let jahr: Int16
        let personen: [(id: String, name: String)]
        let flags: UInt8
    }

    var version: Int = PhoneSuchIndex.aktuelleVersion
    var basis: String
    var geteilteAlben: [String]
    var aufgebautAm: Date
    var letzterDeltaStand: Date?

    // String-Tabellen (internierte Indizes).
    var laender: [String]
    var staedte: [String]
    var regionen: [String]
    var personenIds: [String]
    var personenNamen: [String]

    // Spaltenorientierte Asset-Daten (`-1` = kein Wert, `jahr == 0` = unbekannt).
    var assetIds: [String]
    var assetLaender: [Int32]
    var assetStaedte: [Int32]
    var assetRegionen: [Int32]
    var assetJahre: [Int16]
    var assetFlags: [UInt8]
    /// CSR-Offsets für Personen je Asset (`count == anzahl + 1`).
    var assetPersonenOffset: [Int32]
    /// Flaches Array von Indizes in `personenIds`/`personenNamen`.
    var assetPersonenDaten: [Int32]

    var anzahl: Int { assetIds.count }

    func passt(zuGeteiltenAlben ids: [String]) -> Bool {
        geteilteAlben == ids
    }

    func istFrisch(jetzt: Date) -> Bool {
        jetzt.timeIntervalSince(aufgebautAm) < Self.maxAlter
    }

    func kannDelta(jetzt: Date, geteilteAlben: [String]) -> Bool {
        guard self.geteilteAlben == geteilteAlben else { return false }
        let referenz = letzterDeltaStand ?? aufgebautAm
        let alter = jetzt.timeIntervalSince(referenz)
        return alter >= 0 && alter < Self.deltaMaxAlter
    }

    /// Nur Kombinationen, die der lokale Index exakt abbilden kann (kein Freitext/CLIP,
    /// kein freier Zeitraum, keine Audio-/Other-Medientypen).
    func unterstuetzt(_ auswahl: PhoneSuchAuswahl) -> Bool {
        guard auswahl.freitext.isEmpty, auswahl.zeitraum == nil else { return false }
        if let typ = auswahl.typ, typ != .image && typ != .video { return false }
        return true
    }

    /// Berechnet Trefferzahl, Städte (für `ohneStadt`), Jahre (für `ohneJahr`) und
    /// Personen (für die volle `auswahl`) in einem einzigen linearen Durchlauf.
    func facetten(fuer auswahl: PhoneSuchAuswahl) -> FacettenErgebnis {
        let anzahlAssets = assetIds.count
        guard anzahlAssets > 0, assetPersonenOffset.count == anzahlAssets + 1 else {
            return FacettenErgebnis(treffer: 0, staedte: [], jahre: [], personen: [])
        }

        let zielLand: Int32?
        if let name = auswahl.land {
            guard let idx = laender.firstIndex(of: name) else {
                return FacettenErgebnis(treffer: 0, staedte: [], jahre: [], personen: [])
            }
            zielLand = Int32(idx)
        } else {
            zielLand = nil
        }

        let zielRegion: Int32?
        if let name = auswahl.region {
            guard let idx = regionen.firstIndex(of: name) else {
                return FacettenErgebnis(treffer: 0, staedte: [], jahre: [], personen: [])
            }
            zielRegion = Int32(idx)
        } else {
            zielRegion = nil
        }

        let zielStadt: Int32?
        if let name = auswahl.stadt {
            if let idx = staedte.firstIndex(of: name) {
                zielStadt = Int32(idx)
            } else {
                // Stadt kommt im Index nicht vor → treffer/jahre/personen = 0,
                // aber Städte für `ohneStadt()` können trotzdem existieren.
                zielStadt = -2
            }
        } else {
            zielStadt = nil
        }

        let zielJahr: Int16? = auswahl.jahr.map { Int16(clamping: $0) }

        var zielPersonen: [Int32] = []
        zielPersonen.reserveCapacity(auswahl.personen.count)
        for pid in auswahl.personen {
            guard let idx = personenIds.firstIndex(of: pid) else {
                return FacettenErgebnis(treffer: 0, staedte: [], jahre: [], personen: [])
            }
            zielPersonen.append(Int32(idx))
        }

        let nurFavoriten = auswahl.nurFavoriten
        let nurUnbewertet = auswahl.nurUnbewertet
        let fordereVideo = auswahl.typ == .video
        let fordereBild = auswahl.typ == .image

        var stadtZaehler: [Int32: Int] = [:]
        var jahrZaehler: [Int: Int] = [:]
        var personZaehler: [Int32: Int] = [:]
        var treffer = 0

        for i in 0..<anzahlAssets {
            let flags = assetFlags[i]
            if nurFavoriten && (flags & Self.flagFavorit == 0) { continue }
            if nurUnbewertet && (flags & Self.flagUnbewertet == 0) { continue }
            let istVideo = (flags & Self.flagVideo != 0)
            if fordereVideo && !istVideo { continue }
            if fordereBild && istVideo { continue }

            if let zielLand, assetLaender[i] != zielLand { continue }
            if let zielRegion, assetRegionen[i] != zielRegion { continue }

            let pStart = Int(assetPersonenOffset[i])
            let pEnde = Int(assetPersonenOffset[i + 1])
            if !zielPersonen.isEmpty {
                var alleDa = true
                for z in zielPersonen {
                    var gefunden = false
                    for p in pStart..<pEnde where assetPersonenDaten[p] == z {
                        gefunden = true
                        break
                    }
                    if !gefunden {
                        alleDa = false
                        break
                    }
                }
                if !alleDa { continue }
            }

            let aStadt = assetStaedte[i]
            let aJahr = assetJahre[i]
            let passtStadt = zielStadt.map { aStadt == $0 } ?? true
            let passtJahr = zielJahr.map { aJahr == $0 } ?? true

            if passtJahr && aStadt >= 0 {
                stadtZaehler[aStadt, default: 0] += 1
            }
            if passtStadt && aJahr > 0 {
                jahrZaehler[Int(aJahr), default: 0] += 1
            }
            if passtStadt && passtJahr {
                treffer += 1
                for p in pStart..<pEnde {
                    personZaehler[assetPersonenDaten[p], default: 0] += 1
                }
            }
        }

        var stadtChips: [PhoneOrtsChip] = []
        stadtChips.reserveCapacity(stadtZaehler.count)
        for (idx, anzahl) in stadtZaehler {
            let name = staedte[Int(idx)]
            stadtChips.append(PhoneOrtsChip(id: name, titel: name, anzahl: anzahl))
        }
        stadtChips.sort { a, b in
            a.anzahl != b.anzahl ? a.anzahl > b.anzahl : a.titel < b.titel
        }

        let jahresChips = PhoneOrtsFacettenRechnung.jahresChips(jahrZaehler)

        var personenChips: [PhoneOrtsChip] = []
        personenChips.reserveCapacity(personZaehler.count)
        for (idx, anzahl) in personZaehler {
            let i = Int(idx)
            personenChips.append(PhoneOrtsChip(id: personenIds[i], titel: personenNamen[i], anzahl: anzahl))
        }
        personenChips.sort { a, b in
            a.anzahl != b.anzahl ? a.anzahl > b.anzahl : a.titel < b.titel
        }

        return FacettenErgebnis(
            treffer: treffer,
            staedte: stadtChips,
            jahre: jahresChips,
            personen: personenChips
        )
    }

    // MARK: - Aufbau & Delta-Zusammenführung

    static func bauen(
        aus assets: [Asset],
        basis: String,
        geteilteAlben: [String],
        aufgebautAm: Date = Date(),
        letzterDeltaStand: Date? = nil
    ) -> PhoneSuchIndex {
        var roh: [RohEintrag] = []
        roh.reserveCapacity(assets.count)
        for asset in assets {
            roh.append(rohEintrag(aus: asset))
        }
        return packe(
            eintraege: roh,
            basis: basis,
            geteilteAlben: geteilteAlben,
            aufgebautAm: aufgebautAm,
            letzterDeltaStand: letzterDeltaStand ?? aufgebautAm
        )
    }

    /// Führt inkrementelle Änderungen (neu/aktualisiert und entfernt) in einen neuen
    /// kompakten Index zusammen.
    func zusammengefuehrt(
        aktualisierte: [Asset],
        entfernteIds: Set<String> = [],
        aufgebautAm: Date = Date(),
        letzterDeltaStand: Date? = nil
    ) -> PhoneSuchIndex {
        if aktualisierte.isEmpty && entfernteIds.isEmpty {
            var kopie = self
            kopie.aufgebautAm = aufgebautAm
            kopie.letzterDeltaStand = letzterDeltaStand ?? aufgebautAm
            return kopie
        }

        var aktualisierteMap: [String: RohEintrag] = [:]
        aktualisierteMap.reserveCapacity(aktualisierte.count)
        for asset in aktualisierte {
            aktualisierteMap[asset.id] = Self.rohEintrag(aus: asset)
        }

        var neu: [RohEintrag] = []
        neu.reserveCapacity(assetIds.count + aktualisierte.count)

        var verarbeitet = Set<String>()
        verarbeitet.reserveCapacity(aktualisierteMap.count)

        for i in 0..<assetIds.count {
            let id = assetIds[i]
            if entfernteIds.contains(id) { continue }
            if let ersatz = aktualisierteMap[id] {
                neu.append(ersatz)
                verarbeitet.insert(id)
                continue
            }
            let landIdx = assetLaender[i]
            let stadtIdx = assetStaedte[i]
            let regionIdx = assetRegionen[i]
            let pStart = Int(assetPersonenOffset[i])
            let pEnde = Int(assetPersonenOffset[i + 1])
            var personen: [(id: String, name: String)] = []
            personen.reserveCapacity(pEnde - pStart)
            for p in pStart..<pEnde {
                let pi = Int(assetPersonenDaten[p])
                personen.append((id: personenIds[pi], name: personenNamen[pi]))
            }
            neu.append(RohEintrag(
                id: id,
                land: landIdx >= 0 ? laender[Int(landIdx)] : nil,
                stadt: stadtIdx >= 0 ? staedte[Int(stadtIdx)] : nil,
                region: regionIdx >= 0 ? regionen[Int(regionIdx)] : nil,
                jahr: assetJahre[i],
                personen: personen,
                flags: assetFlags[i]
            ))
        }

        for (id, eintrag) in aktualisierteMap where !verarbeitet.contains(id) && !entfernteIds.contains(id) {
            neu.append(eintrag)
        }

        return Self.packe(
            eintraege: neu,
            basis: basis,
            geteilteAlben: geteilteAlben,
            aufgebautAm: aufgebautAm,
            letzterDeltaStand: letzterDeltaStand ?? aufgebautAm
        )
    }

    // MARK: - Intern

    private static func rohEintrag(aus asset: Asset) -> RohEintrag {
        let jahrString = asset.localDateTime ?? asset.fileCreatedAt
        let jahr = Int16(clamping: PhoneOrtsFacettenRechnung.jahr(aus: jahrString) ?? 0)

        var flags: UInt8 = 0
        if asset.isFavorite { flags |= flagFavorit }
        if asset.type == .video { flags |= flagVideo }
        if asset.exifInfo?.rating == nil { flags |= flagUnbewertet }

        var gesehen = Set<String>()
        var personen: [(id: String, name: String)] = []
        if let liste = asset.people, !liste.isEmpty {
            personen.reserveCapacity(liste.count)
            for person in liste {
                let name = person.name.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, person.isHidden != true, gesehen.insert(person.id).inserted else { continue }
                personen.append((id: person.id, name: name))
            }
        }

        let land = asset.exifInfo?.country.flatMap { $0.isEmpty ? nil : $0 }
        let stadt = asset.exifInfo?.city.flatMap { $0.isEmpty ? nil : $0 }
        let region = asset.exifInfo?.state.flatMap { $0.isEmpty ? nil : $0 }

        return RohEintrag(
            id: asset.id,
            land: land,
            stadt: stadt,
            region: region,
            jahr: jahr,
            personen: personen,
            flags: flags
        )
    }

    private static func packe(
        eintraege: [RohEintrag],
        basis: String,
        geteilteAlben: [String],
        aufgebautAm: Date,
        letzterDeltaStand: Date
    ) -> PhoneSuchIndex {
        var laender: [String] = []
        var landMap: [String: Int32] = [:]
        var staedte: [String] = []
        var stadtMap: [String: Int32] = [:]
        var regionen: [String] = []
        var regionMap: [String: Int32] = [:]
        var personenIds: [String] = []
        var personenNamen: [String] = []
        var personMap: [String: Int32] = [:]

        func interni(_ wert: String?, tabelle: inout [String], map: inout [String: Int32]) -> Int32 {
            guard let wert, !wert.isEmpty else { return -1 }
            if let vorhanden = map[wert] { return vorhanden }
            let idx = Int32(tabelle.count)
            tabelle.append(wert)
            map[wert] = idx
            return idx
        }

        let n = eintraege.count
        var assetIds: [String] = []
        assetIds.reserveCapacity(n)
        var assetLaender: [Int32] = []
        assetLaender.reserveCapacity(n)
        var assetStaedte: [Int32] = []
        assetStaedte.reserveCapacity(n)
        var assetRegionen: [Int32] = []
        assetRegionen.reserveCapacity(n)
        var assetJahre: [Int16] = []
        assetJahre.reserveCapacity(n)
        var assetFlags: [UInt8] = []
        assetFlags.reserveCapacity(n)
        var assetPersonenOffset: [Int32] = [0]
        assetPersonenOffset.reserveCapacity(n + 1)
        var assetPersonenDaten: [Int32] = []

        for e in eintraege {
            assetIds.append(e.id)
            assetLaender.append(interni(e.land, tabelle: &laender, map: &landMap))
            assetStaedte.append(interni(e.stadt, tabelle: &staedte, map: &stadtMap))
            assetRegionen.append(interni(e.region, tabelle: &regionen, map: &regionMap))
            assetJahre.append(e.jahr)
            assetFlags.append(e.flags)

            var gesehen = Set<Int32>()
            for p in e.personen {
                let idx: Int32
                if let vorhanden = personMap[p.id] {
                    idx = vorhanden
                    // Frischer Name gewinnt bei späterem Delta.
                    if personenNamen[Int(vorhanden)] != p.name {
                        personenNamen[Int(vorhanden)] = p.name
                    }
                } else {
                    idx = Int32(personenIds.count)
                    personenIds.append(p.id)
                    personenNamen.append(p.name)
                    personMap[p.id] = idx
                }
                if gesehen.insert(idx).inserted {
                    assetPersonenDaten.append(idx)
                }
            }
            assetPersonenOffset.append(Int32(assetPersonenDaten.count))
        }

        return PhoneSuchIndex(
            basis: basis,
            geteilteAlben: geteilteAlben,
            aufgebautAm: aufgebautAm,
            letzterDeltaStand: letzterDeltaStand,
            laender: laender,
            staedte: staedte,
            regionen: regionen,
            personenIds: personenIds,
            personenNamen: personenNamen,
            assetIds: assetIds,
            assetLaender: assetLaender,
            assetStaedte: assetStaedte,
            assetRegionen: assetRegionen,
            assetJahre: assetJahre,
            assetFlags: assetFlags,
            assetPersonenOffset: assetPersonenOffset,
            assetPersonenDaten: assetPersonenDaten
        )
    }
}
