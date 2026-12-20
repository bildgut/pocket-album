import Foundation
import CoreGraphics

/// Arbeitet die Kandidatenliste ab: paralleler Vorfilter, danach seriell Stufe A
/// und bei Dokumenten Stufe B.
///
/// Das lokale Modell (`FoundationModels`) läuft ohnehin seriell; während es ein
/// Bild einordnet, holt ein begrenztes Vorfilter-Fenster bereits die nächsten
/// Thumbnails, prüft Vision und lädt Treffer-Vorschauen vor. Befunde werden in
/// Batches gesichert (Treffer sofort), damit ein Abbruch nach Stunden kaum etwas
/// verliert und trotzdem nicht 100 000 einzelne SQLite-Transaktionen anfallen.
@Observable
@MainActor
final class InfoBildScanner {

    /// Grund, warum ein Lauf angehalten ist — unterscheidet Nutzerentscheidung
    /// von vorübergehenden Unterbrechungen, die bei Netzwiederkehr automatisch
    /// weiterlaufen dürfen.
    enum PauseGrund: Equatable, Sendable {
        case nutzer
        case fehler(String)
        case modellNichtVerfuegbar(String)
    }

    /// Die Zahlen der Anzeige — **alle allzeit**, nicht lauf-lokal.
    ///
    /// Vorher mischte die Leiste lauf-lokale Zahlen (`geprueft`/`gesamt` = nur
    /// die noch offene Liste) mit einer Allzeit-Zahl (`abgelehnt`). Nach
    /// „Fortsetzen" sprang die Anzeige damit auf „0 von <Rest>" statt auf
    /// „38 412 von 117 305 geprüft". Seit ``lauf(ids:bestand:bereitsAbgelehnt:bekannteIds:)``
    /// den Bestand und die schon abgelehnten Bilder mitbekommt, zählen alle vier
    /// Felder dieselbe Menge.
    struct Fortschritt: Equatable {
        /// Wie viele Bilder des Bestands einen Befund haben — die vor diesem
        /// Lauf erledigten eingerechnet.
        var geprueft = 0
        /// Der ganze Bestand, nicht nur die offene Liste.
        var gesamt = 0
        /// Wie viele davon in einer Rubrik gelandet sind (nur dieser Lauf).
        var gefunden = 0
        /// Wie viele der Sicherheitsfilter abgelehnt hat — allzeit.
        var abgelehnt = 0
        var laeuft = false
    }

    private(set) var fortschritt = Fortschritt()

    /// Vom Nutzer oder durch ein Fehler-Netz angehalten. Bleibt gesetzt, bis
    /// ``fortsetze()`` aufgerufen wird — ``lauf(ids:bestand:bereitsAbgelehnt:bekannteIds:)``
    /// darf die Pause nicht einfach überschreiben, sonst hebt jeder Auslöser von
    /// außen (Sync, Timer) eine Nutzerentscheidung wieder auf.
    private(set) var istPausiert = false

    /// Warum der Lauf angehalten wurde (`nil`, wenn er nicht pausiert ist).
    private(set) var pauseGrund: PauseGrund?

    /// Wie viele Bilder in Folge ohne Befund bleiben dürfen, bevor der Lauf sich
    /// selbst anhält. Netz gegen den Fall, dass etwas grundsätzlich kaputt ist —
    /// Apple Intelligence mitten im Lauf abgeschaltet, Server weg, Schlüssel
    /// ungültig. Ohne dieses Netz arbeitete der Erstlauf die ganze Mediathek ab,
    /// lud für die Vorfilter-Treffer die Vorschauen (~4 GB) und speicherte nichts.
    static let maxFehlschlaegeInFolge = 20

    /// Gleichzeitige Vorfilter-Tasks vor dem seriellen Modell.
    nonisolated static let standardVorfilterFenster = 8

    /// Maximale Zahl vorgemerkter Befunde vor einem gemeinsamen `save()`.
    nonisolated static let speicherBatchGroesse = 50

    /// Zählt die Läufe. Ein Lauf, der nicht mehr der aktuelle ist, darf den
    /// Fortschritt nicht mehr anfassen: Nach „Pausieren" hängt der alte Lauf
    /// noch 1–2 s in einer nicht abbrechbaren Modellantwort; „Fortsetzen" in
    /// diesem Fenster startet bereits den nächsten. Ohne den Zähler setzte der
    /// alte danach `laeuft = false` (Leiste weg, obwohl der neue läuft) und
    /// zählte weiter in dessen Zahlen hoch.
    private var laufGeneration = 0

    private var fehlschlaegeInFolge = 0

    private let einordner: any InfoBildEinordner
    private let bildQuelle: any InfoBildBildQuelle
    private let store: InfoBildStore
    private let vorfilterFenster: Int
    private let speicherBatchGroesse: Int
    private let onTrefferGesichert: (@MainActor () -> Void)?

    init(
        einordner: any InfoBildEinordner,
        bildQuelle: any InfoBildBildQuelle,
        store: InfoBildStore,
        vorfilterFenster: Int = InfoBildScanner.standardVorfilterFenster,
        speicherBatchGroesse: Int = InfoBildScanner.speicherBatchGroesse,
        onTrefferGesichert: (@MainActor () -> Void)? = nil
    ) {
        self.einordner = einordner
        self.bildQuelle = bildQuelle
        self.store = store
        self.vorfilterFenster = max(1, vorfilterFenster)
        self.speicherBatchGroesse = max(1, speicherBatchGroesse)
        self.onTrefferGesichert = onTrefferGesichert
    }

    func pausiere() {
        istPausiert = true
        pauseGrund = .nutzer
        fortschritt.laeuft = false
    }

    private func pausiereAutomatisch(_ grund: PauseGrund) {
        istPausiert = true
        pauseGrund = grund
        fortschritt.laeuft = false
    }

    func fortsetze() {
        istPausiert = false
        pauseGrund = nil
    }

    private enum VorfilterErgebnis: Sendable {
        case abgewiesen
        case nichtVorhanden
        case kandidat(CGImage)
        case fehler(String)
    }

    /// - Parameters:
    ///   - ids: die noch offenen Bilder.
    ///   - bestand: wie viele Bilder es insgesamt gibt. `0` heißt „nur die
    ///     offene Liste zählen" — bequem für Tests.
    ///   - bereitsAbgelehnt: wie viele der Sicherheitsfilter bisher abgelehnt hat.
    ///   - bekannteIds: bereits in der Datenbank vorhandene `assetId`s. Ist
    ///     der Satz vorhanden, sparen neue Einträge den `SELECT`-Roundtrip.
    func lauf(ids: [String],
              bestand: Int = 0,
              bereitsAbgelehnt: Int = 0,
              bekannteIds: Set<String>? = nil) async {
        guard !istPausiert else { return }

        laufGeneration += 1
        let meine = laufGeneration
        fehlschlaegeInFolge = 0

        let gesamt = max(bestand, ids.count)
        var stand = Fortschritt(
            geprueft: max(0, gesamt - ids.count),
            gesamt: gesamt,
            gefunden: 0,
            abgelehnt: bereitsAbgelehnt,
            laeuft: true
        )
        fortschritt = stand

        var bekannte = bekannteIds
        var ungesichert = 0
        var letzteSicherung = ContinuousClock.now
        var letzteAnzeige = ContinuousClock.now

        let einordner = self.einordner
        let bildQuelle = self.bildQuelle
        var fenster: [(id: String, task: Task<VorfilterErgebnis, Never>)] = []
        var naechsterIndex = 0

        func fuelleFenster() {
            while !istPausiert && !Task.isCancelled && laufGeneration == meine
                    && fenster.count < vorfilterFenster && naechsterIndex < ids.count {
                let id = ids[naechsterIndex]
                naechsterIndex += 1
                let task = Self.starteVorfilter(id: id, einordner: einordner, bildQuelle: bildQuelle)
                fenster.append((id, task))
            }
        }

        defer {
            for eintrag in fenster {
                eintrag.task.cancel()
            }
            if ungesichert > 0 {
                store.sichern()
            }
            if laufGeneration == meine {
                stand.laeuft = false
                fortschritt = stand
            }
        }

        fuelleFenster()

        while !fenster.isEmpty {
            if istPausiert || Task.isCancelled || laufGeneration != meine { break }

            let aktuell = fenster.removeFirst()
            fuelleFenster()

            let vorfilterErgebnis = await aktuell.task.value
            guard laufGeneration == meine else { return }
            if istPausiert || Task.isCancelled { break }

            var trefferGefunden = false

            switch vorfilterErgebnis {
            case .abgewiesen:
                vermerkeBefund(aktuell.id, InfoBildBefund.ergebnisOhne, nil, bekannte: &bekannte)
                ungesichert += 1
            case .nichtVorhanden:
                vermerkeBefund(
                    aktuell.id,
                    InfoBildBefund.ergebnisFehlt,
                    nil,
                    bekannte: &bekannte,
                    setztFehlschlaegeZurueck: false
                )
                ungesichert += 1
            case .fehler(let grund):
                AppLogger.ui.debug("InfoBild: Bild \(aktuell.id) nicht ladbar — \(grund)")
                zaehleFehlschlag(grund)
            case .kandidat(let vorschau):
                let weiter = await verarbeiteKandidat(
                    id: aktuell.id,
                    vorschau: vorschau,
                    meine: meine,
                    stand: &stand,
                    ungesichert: &ungesichert,
                    trefferGefunden: &trefferGefunden,
                    bekannte: &bekannte
                )
                guard weiter else { return }
            }

            stand.geprueft += 1

            let jetzt = ContinuousClock.now
            if trefferGefunden
                || ungesichert >= speicherBatchGroesse
                || (ungesichert > 0 && jetzt - letzteSicherung >= .seconds(2)) {
                store.sichern()
                ungesichert = 0
                letzteSicherung = jetzt
                if trefferGefunden {
                    onTrefferGesichert?()
                }
            }

            if trefferGefunden || jetzt - letzteAnzeige >= .milliseconds(100) {
                if istPausiert { stand.laeuft = false }
                fortschritt = stand
                letzteAnzeige = jetzt
            }
        }
    }

    private nonisolated static func starteVorfilter(
        id: String,
        einordner: any InfoBildEinordner,
        bildQuelle: any InfoBildBildQuelle
    ) -> Task<VorfilterErgebnis, Never> {
        Task.detached(priority: .utility) {
            do {
                try Task.checkCancellation()
                let thumbnail = try await bildQuelle.thumbnail(assetId: id)
                try Task.checkCancellation()
                guard await einordner.vorfilterBesteht(thumbnail) else {
                    return .abgewiesen
                }
                try Task.checkCancellation()
                let vorschau = try await bildQuelle.vorschau(assetId: id)
                return .kandidat(vorschau)
            } catch is InfoBildBildQuelleFehler {
                return .nichtVorhanden
            } catch {
                return .fehler(error.localizedDescription)
            }
        }
    }

    private func verarbeiteKandidat(
        id: String,
        vorschau: CGImage,
        meine: Int,
        stand: inout Fortschritt,
        ungesichert: inout Int,
        trefferGefunden: inout Bool,
        bekannte: inout Set<String>?
    ) async -> Bool {
        do {
            let art = try await einordner.art(vorschau)
            guard laufGeneration == meine else { return false }
            guard art == .dokument else {
                vermerkeBefund(id, art.rawValue, nil, bekannte: &bekannte)
                ungesichert += 1
                if art == .screenshot {
                    stand.gefunden += 1
                    trefferGefunden = true
                }
                return true
            }
            // Scheitert Stufe B, bleibt es ein Dokument ohne Unterart und landet
            // in „Alle Dokumente" — besser als gar nicht.
            let unterart = try? await einordner.unterart(vorschau)
            guard laufGeneration == meine else { return false }
            vermerkeBefund(id, art.rawValue, unterart?.rawValue, bekannte: &bekannte)
            ungesichert += 1
            stand.gefunden += 1
            trefferGefunden = true
        } catch let fehler as InfoBildFehler {
            guard laufGeneration == meine else { return false }
            switch fehler {
            case .abgelehnt:
                vermerkeBefund(id, InfoBildBefund.ergebnisAbgelehnt, nil, bekannte: &bekannte)
                ungesichert += 1
                stand.abgelehnt += 1
            case .modellNichtVerfuegbar(let grund):
                AppLogger.ui.warning("InfoBild: Lauf hält an — \(grund, privacy: .public)")
                pausiereAutomatisch(.modellNichtVerfuegbar(grund))
            case .sonstiges(let grund):
                // Kein Befund: Der nächste Lauf fragt erneut.
                AppLogger.ui.debug("InfoBild: \(id) übersprungen — \(grund)")
                zaehleFehlschlag(grund)
            }
        } catch {
            guard laufGeneration == meine else { return false }
            AppLogger.ui.debug("InfoBild: Einordnung für \(id) fehlgeschlagen — \(error.localizedDescription)")
            zaehleFehlschlag(error.localizedDescription)
        }
        return true
    }

    /// Ein Bild ohne Befund. Reißen es zu viele in Folge, ist nicht das Bild das
    /// Problem, sondern das Modell oder der Server — dann hält der Lauf an,
    /// statt stundenlang ins Leere zu laufen.
    private func zaehleFehlschlag(_ grund: String) {
        fehlschlaegeInFolge += 1
        guard fehlschlaegeInFolge >= Self.maxFehlschlaegeInFolge else { return }
        AppLogger.ui.warning(
            "InfoBild: \(Self.maxFehlschlaegeInFolge) Fehlschläge in Folge — Lauf hält an. Zuletzt: \(grund, privacy: .public)")
        pausiereAutomatisch(.fehler(grund))
    }

    private func vermerkeBefund(
        _ id: String,
        _ ergebnis: String,
        _ unterart: String?,
        bekannte: inout Set<String>?,
        setztFehlschlaegeZurueck: Bool = true
    ) {
        if setztFehlschlaegeZurueck {
            fehlschlaegeInFolge = 0
        }
        let bekanntNeu: Bool
        if bekannte != nil {
            bekanntNeu = bekannte!.insert(id).inserted
        } else {
            bekanntNeu = false
        }
        store.vermerke(assetId: id, ergebnis: ergebnis, unterart: unterart,
                       promptVersion: InfoBildPrompt.promptVersion,
                       filterVersion: InfoBildPrompt.filterVersion,
                       bekanntNeu: bekanntNeu)
    }
}
