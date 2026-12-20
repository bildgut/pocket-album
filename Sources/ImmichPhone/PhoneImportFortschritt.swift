import Foundation
import Observation

/// Globaler Fortschrittszustand für laufende iOS-Import-Uploads (überlebt das Schließen des Sheets).
@Observable @MainActor
final class PhoneImportFortschritt {
    static let shared = PhoneImportFortschritt()

    private(set) var istAktiv = false
    private(set) var gesamt = 0
    private(set) var erledigt = 0
    private(set) var hochgeladen = 0
    private(set) var duplikate = 0
    private(set) var fehlgeschlagen = 0
    private(set) var aktuellerName: String?
    private(set) var brichtAb = false
    private(set) var letzteZusammenfassung: PhoneImportZusammenfassung?

    private var aktiverTask: Task<Void, Never>?

    var fortschritt: Double {
        guard gesamt > 0 else { return 0 }
        return min(1.0, Double(erledigt) / Double(gesamt))
    }

    var statusText: String {
        if brichtAb {
            return String(localized: "Cancelling upload…")
        }
        if gesamt <= 0 {
            return String(localized: "Preparing upload…")
        }
        let angezeigterSchritt = min(gesamt, erledigt + 1)
        if let aktuellerName, !aktuellerName.isEmpty {
            return String(localized: "Uploading \(angezeigterSchritt) of \(gesamt): \(aktuellerName)")
        }
        return String(localized: "Uploading \(angezeigterSchritt) of \(gesamt)…")
    }

    func starte(gesamt: Int, task: Task<Void, Never>) {
        aktiverTask?.cancel()
        aktiverTask = task
        istAktiv = true
        self.gesamt = max(0, gesamt)
        erledigt = 0
        hochgeladen = 0
        duplikate = 0
        fehlgeschlagen = 0
        aktuellerName = nil
        brichtAb = false
        letzteZusammenfassung = nil
    }

    func aktualisiere(
        erledigt: Int,
        hochgeladen: Int,
        duplikate: Int,
        fehlgeschlagen: Int,
        aktuellerName: String?
    ) {
        self.erledigt = erledigt
        self.hochgeladen = hochgeladen
        self.duplikate = duplikate
        self.fehlgeschlagen = fehlgeschlagen
        self.aktuellerName = aktuellerName
    }

    func beende(zusammenfassung: PhoneImportZusammenfassung) {
        istAktiv = false
        brichtAb = false
        aktuellerName = nil
        aktiverTask = nil
        letzteZusammenfassung = zusammenfassung
    }

    func abbrechen() {
        guard istAktiv, !brichtAb else { return }
        brichtAb = true
        aktiverTask?.cancel()
    }

    func verwerfeZusammenfassung() {
        letzteZusammenfassung = nil
    }
}
