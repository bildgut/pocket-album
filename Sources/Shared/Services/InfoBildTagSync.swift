import CryptoKit
import Foundation
import OSLog

/// Festes Tag-Schema für automatisch erkannte Dokumente und Screenshots in Immich.
///
/// Bewusst nur positive Befunde (`dokument`/`screenshot`), damit normale Fotos
/// (`foto`/`ohne`/`refused`/`missing`) die Tag-Liste auf dem Server nicht fluten.
enum InfoBildTagPfad {
    static let screenshots = "Screenshots"
    static let dokumenteBelege = "Dokumente/Belege"
    static let dokumenteNotizen = "Dokumente/Notizen"
    static let dokumenteInformationen = "Dokumente/Informationen"
    static let dokumenteRezepte = "Dokumente/Rezepte"
    static let dokumenteAusweise = "Dokumente/Ausweise"
    static let dokumenteSonstiges = "Dokumente/Sonstiges"

    static let allePfade: [String] = [
        screenshots,
        dokumenteBelege,
        dokumenteNotizen,
        dokumenteInformationen,
        dokumenteRezepte,
        dokumenteAusweise,
        dokumenteSonstiges,
    ]

    static func pfad(ergebnis: String, unterart: String?) -> String? {
        switch InfoBildArt(rawValue: ergebnis) {
        case .screenshot:
            return screenshots
        case .dokument:
            switch unterart.flatMap(InfoBildUnterart.init(rawValue:)) {
            case .beleg: return dokumenteBelege
            case .notiz: return dokumenteNotizen
            case .information: return dokumenteInformationen
            case .rezept: return dokumenteRezepte
            case .ausweis: return dokumenteAusweise
            case .sonstiges, nil: return dokumenteSonstiges
            }
        case .foto, nil:
            return nil
        }
    }
}

/// Schmaler API-Vertrag für den Tag-Abgleich — erlaubt Tests ohne Netzwerk.
protocol InfoBildTagAPI: Sendable {
    func getTags() async throws -> [TagInfo]
    func createTag(path: String) async throws -> TagInfo
    func tagAssets(tagId: String, assetIds: [String]) async throws
    func untagAssets(tagId: String, assetIds: [String]) async throws
}

extension ImmichAPIClient: InfoBildTagAPI {}

/// Unterschied zwischen lokalem Soll-Zustand (`InfoBildBefund`) und zuletzt
/// bestätigtem Server-Stand (`infobild-tag-sync.json`).
struct InfoBildTagDiff: Equatable, Sendable {
    let zuSetzen: [String: [String]]
    let zuEntfernen: [String: [String]]

    var istLeer: Bool { zuSetzen.isEmpty && zuEntfernen.isEmpty }

    static func berechne(soll: [String: String], ist: [String: String]) -> InfoBildTagDiff {
        var setzen: [String: [String]] = [:]
        var entfernen: [String: [String]] = [:]

        for (assetId, sollPfad) in soll {
            let istPfad = ist[assetId]
            if istPfad == sollPfad { continue }
            if let istPfad {
                entfernen[istPfad, default: []].append(assetId)
            }
            setzen[sollPfad, default: []].append(assetId)
        }

        for (assetId, istPfad) in ist where soll[assetId] == nil {
            entfernen[istPfad, default: []].append(assetId)
        }

        return InfoBildTagDiff(
            zuSetzen: setzen.mapValues { $0.sorted() },
            zuEntfernen: entfernen.mapValues { $0.sorted() }
        )
    }
}

/// Persistiert den zuletzt bestätigten Tag-Stand pro Konto als leichtgewichtige
/// JSON-Datei — ohne SwiftData-Schema-Migration.
struct InfoBildTagSpeicher: Sendable {
    let dateiURL: URL

    init(dateiURL: URL = AppEnvironment.supportDirectory.appending(path: "infobild-tag-sync.json")) {
        self.dateiURL = dateiURL
    }

    /// SHA-256-Fingerabdruck aus Server-URL und API-Key; der Klartext-Key landet
    /// niemals auf der Platte.
    static func kontoSchluessel(baseURL: URL, apiKey: String) -> String {
        let roh = "\(baseURL.absoluteString)\n\(apiKey)"
        return SHA256.hash(data: Data(roh.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func lade(kontoSchluessel: String) -> [String: String] {
        guard let daten = try? Data(contentsOf: dateiURL),
              let gesamt = try? JSONDecoder().decode([String: [String: String]].self, from: daten)
        else { return [:] }
        return gesamt[kontoSchluessel] ?? [:]
    }

    func speichere(_ eintraege: [String: String], kontoSchluessel: String) {
        var gesamt: [String: [String: String]] = [:]
        if let daten = try? Data(contentsOf: dateiURL),
           let vorhanden = try? JSONDecoder().decode([String: [String: String]].self, from: daten) {
            gesamt = vorhanden
        }
        gesamt[kontoSchluessel] = eintraege
        do {
            try FileManager.default.createDirectory(
                at: dateiURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let daten = try encoder.encode(gesamt)
            try daten.write(to: dateiURL, options: .atomic)
        } catch {
            AppLogger.ui.warning("InfoBildTagSync: Speicher nicht geschrieben — \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Spiegelt positive `InfoBildBefund`-Einträge automatisch als hierarchische
/// Immich-Tags auf den Server.
actor InfoBildTagSync {
    struct Ergebnis: Equatable, Sendable {
        var gesetzt: Int = 0
        var entfernt: Int = 0
        var fehlgeschlagen: Bool = false
        var gesperrtWegenBerechtigung: Bool = false

        var hatAenderungen: Bool { gesetzt > 0 || entfernt > 0 }
    }

    private let speicher: InfoBildTagSpeicher
    private let chunkGroesse: Int
    private var tagIdsNachPfad: [String: String] = [:]
    private var geladeneKontoSchluessel: String?
    private var gesperrtWegen403 = false

    init(speicher: InfoBildTagSpeicher = InfoBildTagSpeicher(), chunkGroesse: Int = 250) {
        self.speicher = speicher
        self.chunkGroesse = max(1, chunkGroesse)
    }

    func zuruecksetzen() {
        tagIdsNachPfad.removeAll()
        geladeneKontoSchluessel = nil
        gesperrtWegen403 = false
    }

    func synchronisiere(
        soll: [String: String],
        kontoSchluessel: String,
        api: any InfoBildTagAPI
    ) async -> Ergebnis {
        if geladeneKontoSchluessel != kontoSchluessel {
            tagIdsNachPfad.removeAll()
            gesperrtWegen403 = false
            geladeneKontoSchluessel = kontoSchluessel
        }

        if gesperrtWegen403 {
            return Ergebnis(gesperrtWegenBerechtigung: true)
        }

        var ist = speicher.lade(kontoSchluessel: kontoSchluessel)
        let diff = InfoBildTagDiff.berechne(soll: soll, ist: ist)
        guard !diff.istLeer else { return Ergebnis() }

        let anzahlSetzen = diff.zuSetzen.values.reduce(0) { $0 + $1.count }
        let anzahlEntfernen = diff.zuEntfernen.values.reduce(0) { $0 + $1.count }
        AppLogger.ui.info(
            "InfoBildTagSync: Abgleich startet (\(anzahlSetzen, privacy: .public) setzen, \(anzahlEntfernen, privacy: .public) entfernen)"
        )

        var ergebnis = Ergebnis()
        do {
            try await loeseTagIdsAuf(
                benoetigtePfade: Set(diff.zuSetzen.keys).union(diff.zuEntfernen.keys),
                anzulegendePfade: Array(diff.zuSetzen.keys).sorted(),
                api: api
            )

            for pfad in diff.zuEntfernen.keys.sorted() {
                let ids = diff.zuEntfernen[pfad] ?? []
                guard let tagId = tagIdsNachPfad[pfad] else {
                    for id in ids where ist[id] == pfad {
                        ist.removeValue(forKey: id)
                    }
                    speicher.speichere(ist, kontoSchluessel: kontoSchluessel)
                    ergebnis.entfernt += ids.count
                    continue
                }
                for chunk in Self.zerlege(ids, groesse: chunkGroesse) {
                    try Task.checkCancellation()
                    try await api.untagAssets(tagId: tagId, assetIds: chunk)
                    for id in chunk where ist[id] == pfad {
                        ist.removeValue(forKey: id)
                    }
                    speicher.speichere(ist, kontoSchluessel: kontoSchluessel)
                    ergebnis.entfernt += chunk.count
                }
            }

            for pfad in diff.zuSetzen.keys.sorted() {
                let ids = diff.zuSetzen[pfad] ?? []
                guard let tagId = tagIdsNachPfad[pfad] else {
                    AppLogger.ui.warning("InfoBildTagSync: Tag-ID für \(pfad, privacy: .public) fehlt")
                    ergebnis.fehlgeschlagen = true
                    break
                }
                for chunk in Self.zerlege(ids, groesse: chunkGroesse) {
                    try Task.checkCancellation()
                    try await api.tagAssets(tagId: tagId, assetIds: chunk)
                    for id in chunk {
                        ist[id] = pfad
                    }
                    speicher.speichere(ist, kontoSchluessel: kontoSchluessel)
                    ergebnis.gesetzt += chunk.count
                }
            }
        } catch is CancellationError {
            // Stiller Abbruch bei App-Ende oder Kontowechsel.
        } catch let fehler as APIError where Self.istBerechtigungsfehler(fehler) {
            gesperrtWegen403 = true
            ergebnis.gesperrtWegenBerechtigung = true
            AppLogger.ui.warning(
                "InfoBildTagSync: API-Key hat keine Tag-Berechtigung (HTTP 403) — Tag-Abgleich für dieses Konto pausiert"
            )
        } catch {
            if !Task.isCancelled {
                ergebnis.fehlgeschlagen = true
                AppLogger.ui.warning(
                    "InfoBildTagSync: Abgleich fehlgeschlagen — \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        if ergebnis.hatAenderungen {
            AppLogger.ui.info(
                "InfoBildTagSync: Abgleich fertig (\(ergebnis.gesetzt, privacy: .public) gesetzt, \(ergebnis.entfernt, privacy: .public) entfernt)"
            )
        }

        return ergebnis
    }

    private func loeseTagIdsAuf(
        benoetigtePfade: Set<String>,
        anzulegendePfade: [String],
        api: any InfoBildTagAPI
    ) async throws {
        if benoetigtePfade.contains(where: { tagIdsNachPfad[$0] == nil }) {
            try Task.checkCancellation()
            let tags = try await api.getTags()
            for tag in tags {
                tagIdsNachPfad[tag.value] = tag.id
            }
        }

        for pfad in anzulegendePfade where tagIdsNachPfad[pfad] == nil {
            try Task.checkCancellation()
            let tag = try await api.createTag(path: pfad)
            tagIdsNachPfad[tag.value] = tag.id
            tagIdsNachPfad[pfad] = tag.id
        }
    }

    private static func istBerechtigungsfehler(_ fehler: APIError) -> Bool {
        if case .httpError(403) = fehler { return true }
        return false
    }

    private static func zerlege(_ ids: [String], groesse: Int) -> [[String]] {
        guard !ids.isEmpty else { return [] }
        return stride(from: 0, to: ids.count, by: groesse).map { start in
            Array(ids[start..<min(start + groesse, ids.count)])
        }
    }
}
