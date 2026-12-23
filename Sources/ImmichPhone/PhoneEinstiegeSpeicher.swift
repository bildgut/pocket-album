import Foundation

/// Persistenter Schnappschuss der Entdecken-Einstiege (`/api/people` und Jahresspanne).
/// Wird beim Start sofort angezeigt, damit Personenliste und Jahre ohne Wartezeit da sind.
struct PhoneEinstiegeSnapshot: Codable, Sendable, Equatable {
    static let aktuelleVersion = 1
    /// Jünger als das → beim Öffnen kein sofortiger Netz-Refresh nötig.
    static let maxAlter: TimeInterval = 5 * 60

    var version: Int = PhoneEinstiegeSnapshot.aktuelleVersion
    var basis: String
    var personen: [Person]
    var jahre: [Int]
    var aktualisiertAm: Date
    var geteilteAlben: [String]?

    func passt(zuGeteiltenAlben ids: [String]) -> Bool {
        (geteilteAlben ?? []) == ids
    }

    func istFrisch(jetzt: Date) -> Bool {
        jetzt.timeIntervalSince(aktualisiertAm) < Self.maxAlter
    }
}

/// Liest und schreibt `entdecken_einstiege.json` im `supportDirectory`.
/// Bewusst kein SwiftData-`@Model` — Wegwerfdaten wie `orte_katalog.json`.
struct PhoneEinstiegeSpeicher: Sendable {
    let datei: URL

    static var standard: PhoneEinstiegeSpeicher {
        PhoneEinstiegeSpeicher(datei: AppEnvironment.supportDirectory.appending(path: "entdecken_einstiege.json"))
    }

    func laden(basis: URL) -> PhoneEinstiegeSnapshot? {
        guard let data = try? Data(contentsOf: datei) else { return nil }
        let snapshot: PhoneEinstiegeSnapshot
        do {
            snapshot = try JSONDecoder().decode(PhoneEinstiegeSnapshot.self, from: data)
        } catch {
            AppLogger.cache.error("Einstiege-Cache nicht lesbar, wird neu geladen: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard snapshot.version == PhoneEinstiegeSnapshot.aktuelleVersion,
              snapshot.basis == basis.absoluteString
        else { return nil }
        return snapshot
    }

    func speichern(_ snapshot: PhoneEinstiegeSnapshot) {
        do {
            try JSONEncoder().encode(snapshot).write(to: datei, options: .atomic)
        } catch {
            AppLogger.cache.error("Einstiege-Cache nicht gespeichert: \(error.localizedDescription, privacy: .public)")
        }
    }

    func loeschen() {
        try? FileManager.default.removeItem(at: datei)
    }
}
