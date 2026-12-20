import Foundation
import Network

/// Zeitfenster für den schnellen „Neu auf diesem iPhone“-Scan.
enum PhoneImportZeitraum: String, CaseIterable, Identifiable, Sendable {
    case tage7
    case tage14
    case tage30
    case alle

    var id: Self { self }

    var titel: String {
        switch self {
        case .tage7: return String(localized: "Last 7 Days")
        case .tage14: return String(localized: "Last 14 Days")
        case .tage30: return String(localized: "Last 30 Days")
        case .alle: return String(localized: "All Photos")
        }
    }

    /// Mitternacht vor `N - 1` Tagen im gegebenen Kalender, oder `nil` für alle Fotos.
    func startDatum(ab jetzt: Date = Date(), kalender: Calendar = .current) -> Date? {
        let tage: Int
        switch self {
        case .tage7: tage = 7
        case .tage14: tage = 14
        case .tage30: tage = 30
        case .alle: return nil
        }
        let heuteStart = kalender.startOfDay(for: jetzt)
        return kalender.date(byAdding: .day, value: -(tage - 1), to: heuteStart)
    }
}

/// Ein Album aus Apple Fotos als Quelle für den Reise-Import.
struct PhoneAppleAlbumInfo: Identifiable, Hashable, Sendable {
    let id: String
    let titel: String
    let anzahl: Int
}

/// Quelle der angezeigten Apple-Fotos-Kandidaten.
enum PhoneImportQuelle: Hashable, Sendable {
    case zeitraum(PhoneImportZeitraum)
    case appleAlbum(PhoneAppleAlbumInfo)

    var anzeigeTitel: String {
        switch self {
        case .zeitraum(let zeitraum): return zeitraum.titel
        case .appleAlbum(let album): return album.titel
        }
    }
}

/// Ergebnis des lokalen SHA-1- und Server-Vorabchecks für ein Apple-Foto.
enum PhoneImportKandidatStatus: Equatable, Sendable {
    case wirdGeprueft
    case neu
    case bereitsAufServer(assetId: String)
    /// Original liegt aktuell nur in iCloud; wird beim Upload nachgeladen und vorher per SHA-1 geprüft.
    case nurInICloud
    case fehler(String)
}

/// Ein einzelner Import-Kandidat aus Apple Fotos.
struct PhoneImportKandidat: Identifiable, Equatable, Sendable {
    let id: String
    let dateiname: String
    let erstellungsDatum: Date
    let aenderungsDatum: Date
    let istVideo: Bool
    let dauerSekunden: TimeInterval
    let istLivePhoto: Bool
    let istFavorit: Bool
    var status: PhoneImportKandidatStatus
    var sha1Hex: String?

    var istNeuOderICloud: Bool {
        switch status {
        case .neu, .nurInICloud:
            return true
        case .wirdGeprueft, .bereitsAufServer, .fehler:
            return false
        }
    }

    var dauerKurz: String? {
        guard istVideo, dauerSekunden.isFinite, dauerSekunden >= 1 else { return nil }
        let gesamt = Int(dauerSekunden)
        let minuten = gesamt / 60
        let sekunden = gesamt % 60
        return String(format: "%d:%02d", minuten, sekunden)
    }
}

/// Zusammenfassung eines abgeschlossenen oder abgebrochenen Upload-Laufs.
struct PhoneImportZusammenfassung: Equatable, Sendable {
    let hochgeladen: Int
    let duplikate: Int
    let insAlbumHinzugefuegt: Int
    let fehlgeschlagen: Int
    let abgebrochen: Bool
    let fehlerMeldungen: [String]

    var hatAenderungen: Bool {
        hochgeladen > 0 || insAlbumHinzugefuegt > 0
    }

    var kurzText: String {
        var teile: [String] = []
        if hochgeladen > 0 {
            teile.append(String(localized: "\(hochgeladen) uploaded"))
        }
        if duplikate > 0 {
            teile.append(String(localized: "\(duplikate) already on server"))
        }
        if fehlgeschlagen > 0 {
            teile.append(String(localized: "\(fehlgeschlagen) failed"))
        }
        if abgebrochen {
            teile.append(String(localized: "Cancelled"))
        }
        if teile.isEmpty {
            return String(localized: "Nothing uploaded")
        }
        return teile.joined(separator: " · ")
    }
}

/// Persistierte Einstellungen für den Apple-Fotos-Import (immer in `AppEnvironment.defaults`).
enum PhoneImportEinstellungen {
    static let nurWLANKey = "phoneImportNurWLAN"
    static let zeitraumKey = "phoneImportZeitraum"

    static func nurWLAN(defaults: UserDefaults = AppEnvironment.defaults) -> Bool {
        guard defaults.object(forKey: nurWLANKey) != nil else { return true }
        return defaults.bool(forKey: nurWLANKey)
    }

    static func setzeNurWLAN(_ wert: Bool, defaults: UserDefaults = AppEnvironment.defaults) {
        defaults.set(wert, forKey: nurWLANKey)
    }

    static func zeitraum(defaults: UserDefaults = AppEnvironment.defaults) -> PhoneImportZeitraum {
        guard let raw = defaults.string(forKey: zeitraumKey),
              let parsed = PhoneImportZeitraum(rawValue: raw) else {
            return .tage14
        }
        return parsed
    }

    static func setzeZeitraum(_ zeitraum: PhoneImportZeitraum, defaults: UserDefaults = AppEnvironment.defaults) {
        defaults.set(zeitraum.rawValue, forKey: zeitraumKey)
    }
}

/// Prüft, ob ein Upload angesichts von „Nur WLAN“ und Netztyp starten darf.
enum PhoneImportNetzRegel {
    static func darfLaden(nurWLAN: Bool, istTeuer: Bool, erzwingeMobilfunk: Bool) -> Bool {
        !nurWLAN || !istTeuer || erzwingeMobilfunk
    }
}

/// Leichter Beobachter für getaktete Verbindungen (Mobilfunk / Hotspot).
final class PhoneNetzMonitor: @unchecked Sendable {
    static let shared = PhoneNetzMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.ralksta.pocketalbum.import.network")
    private let lock = NSLock()
    private var _istTeuer = false

    var istTeuer: Bool {
        lock.withLock { _istTeuer }
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let teuer = path.isExpensive || path.isConstrained
            self?.lock.withLock {
                self?._istTeuer = teuer
            }
        }
        monitor.start(queue: queue)
    }
}
