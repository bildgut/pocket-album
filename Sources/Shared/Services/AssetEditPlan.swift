import CoreGraphics
import Foundation

/// Rechnet die neue Bearbeitungsliste eines Assets aus der bestehenden aus.
///
/// **Warum das nötig ist.** `PUT /api/assets/{id}/edits` **ersetzt** die Liste, es hängt
/// nichts an. Am 06.09.2026 nachgemessen — zweimal „Drehen" hintereinander:
///
/// ```
/// VOR:  {"edits":[{"id":"8d482372…","action":"rotate","parameters":{"angle":90}}]}
/// NACH: {"edits":[{"id":"816f5aed…","action":"rotate","parameters":{"angle":90}}]}
/// ```
///
/// Neue Kennung, gleicher Winkel: Der zweite Klick hat denselben Zustand noch einmal
/// gesetzt. Genau deshalb ließ sich ein Foto nur ein einziges Mal drehen und stand danach
/// fest. Der Winkel muss also fortgeschrieben werden: 90 → 180 → 270 → 0.
///
/// Die Einträge bleiben absichtlich untypisierte Wörterbücher. Immich kennt neben
/// `rotate` weitere Aktionen (Belichtung, Kontrast, Sättigung, Beschnitt, Spiegelung),
/// und weil der PUT die **ganze** Liste ersetzt, würde jede Bearbeitung verlorengehen, die
/// dieser Client nicht modelliert. Unbekanntes unverändert durchzureichen ist hier die
/// verlässlichere Wahl gegenüber einem vollständigen Modell, das beim nächsten
/// Server-Update wieder unvollständig ist.
enum AssetEditPlan {

    static let rotateAction = "rotate"
    static let cropAction = "crop"
    static let mirrorAction = "mirror"
    static let wholePicture = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Der aktuell gesetzte Drehwinkel in Grad (0, wenn keine Drehung hinterlegt ist).
    static func currentRotation(in edits: [[String: Any]]) -> Double {
        for edit in edits where edit["action"] as? String == rotateAction {
            if let parameters = edit["parameters"] as? [String: Any],
               let angle = number(parameters["angle"]) {
                return normalized(angle)
            }
        }
        return 0
    }

    /// Die Liste, die den bestehenden Zustand um `delta` Grad im Uhrzeigersinn (wie gesehen)
    /// weiterdreht.
    ///
    /// - Ein bestehender `rotate`-Eintrag bleibt **an seiner Position**; nach ihm liegende
    ///   `mirror`-Schritte kehren die Drehrichtung um, daher wird `delta` bei ungerader
    ///   Anzahl solcher Spiegelungen invertiert.
    /// - Fehlt bisher ein `rotate`-Eintrag, wird er bei `!= 0°` hinten angehängt.
    /// - Ergibt die Summe `0°`, entfällt der Dreh-Eintrag ganz — das Foto ist dann wieder
    ///   in der Ausgangslage, und ohne Eintrag ist es für den Server auch wieder
    ///   unbearbeitet, statt eine Drehung um null Grad mitzuschleppen.
    /// - Alle Nicht-Dreh-Einträge bleiben an ihrer Position erhalten; vom Server vergebene
    ///   `id`-Felder werden abgeworfen.
    static func rotating(by delta: Double, in edits: [[String: Any]]) -> [[String: Any]] {
        let rotateIndex = edits.firstIndex { $0["action"] as? String == rotateAction }
        let mirrorsAfter = rotateIndex.map { index in
            edits[index...].filter { $0["action"] as? String == mirrorAction }.count
        } ?? 0
        let effectiveDelta = mirrorsAfter % 2 == 1 ? -delta : delta
        let neuerWinkel = normalized(currentRotation(in: edits) + effectiveDelta)

        if let rotateIndex {
            if neuerWinkel == 0 {
                return stripIds(in: edits.filter { $0["action"] as? String != rotateAction })
            }
            var ergebnis = stripIds(in: edits)
            var eintrag = ergebnis[rotateIndex]
            var params = eintrag["parameters"] as? [String: Any] ?? [:]
            params["angle"] = neuerWinkel
            eintrag["parameters"] = params
            ergebnis[rotateIndex] = eintrag
            return ergebnis
        }

        var ergebnis = stripIds(in: edits)
        if neuerWinkel != 0 {
            ergebnis.append(["action": rotateAction, "parameters": ["angle": neuerWinkel]])
        }
        return ergebnis
    }

    /// Aufrechte Pixelmaße des Originals nach Anwendung von EXIF-Orientierung 5–8.
    static func uprightDimensions(width: Int?, height: Int?, orientation: String?) -> (width: Int, height: Int)? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        let code = orientation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ["5", "6", "7", "8"].contains(code) ? (height, width) : (width, height)
    }

    /// Der normierte Beschnitt (`0…1`) aus `edits`, bezogen auf die aufrechten Maße
    /// `width` × `height`; ohne Beschnitt oder bei ungültigen Maßen `wholePicture`.
    static func currentCrop(in edits: [[String: Any]], width: Int, height: Int) -> CGRect {
        guard width > 0, height > 0,
              let step = edits.first(where: { $0["action"] as? String == cropAction }),
              let parameters = step["parameters"] as? [String: Any] else {
            return wholePicture
        }
        let x = number(parameters["x"]) ?? 0
        let y = number(parameters["y"]) ?? 0
        let w = number(parameters["width"]) ?? Double(width)
        let h = number(parameters["height"]) ?? Double(height)
        let rect = CGRect(
            x: x / Double(width),
            y: y / Double(height),
            width: w / Double(width),
            height: h / Double(height)
        )
        let inside = rect.intersection(wholePicture)
        return inside.isNull || inside.isEmpty ? wholePicture : inside
    }

    /// Ersetzt den Beschnitt in `edits` (alter `crop` fliegt raus, neuer kommt an Index 0
    /// in Pixeln des aufrechten Originals). Vollbild innerhalb der Toleranz `0.0005`
    /// entfernt den Beschnitt ganz.
    static func cropping(rect: CGRect, width: Int, height: Int, in edits: [[String: Any]]) -> [[String: Any]] {
        var ergebnis = stripIds(in: edits.filter { $0["action"] as? String != cropAction })
        if let step = cropStep(rect: rect, width: width, height: height) {
            ergebnis.insert(step, at: 0)
        }
        return ergebnis
    }

    /// Hängt eine Spiegelung (`"horizontal"` oder `"vertical"`) an `edits` an bzw. hebt eine
    /// direkt vorangehende Spiegelung auf derselben Achse wieder auf.
    static func mirroring(axis: String, in edits: [[String: Any]]) -> [[String: Any]] {
        let normalizedAxis = axis.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedAxis == "horizontal" || normalizedAxis == "vertical" else {
            return stripIds(in: edits)
        }
        var ergebnis = stripIds(in: edits)
        if let last = ergebnis.last,
           last["action"] as? String == mirrorAction,
           let params = last["parameters"] as? [String: Any],
           (params["axis"] as? String)?.lowercased() == normalizedAxis {
            ergebnis.removeLast()
        } else {
            ergebnis.append([
                "action": mirrorAction,
                "parameters": ["axis": normalizedAxis],
            ])
        }
        return ergebnis
    }

    /// Ob ein Asset serverseitig (`PUT /api/assets/{id}/edits`) bearbeitet werden darf:
    /// eigenes Standbild, kein Live Photo, keine 360°-Projektion (`EQUIRECTANGULAR`),
    /// kein `.gif`, `.svg` oder `.insp`.
    static func canEditServerSide(
        asset: Asset,
        currentUserId: String?,
        ownerId: String? = nil,
        projectionType: String? = nil,
        originalMimeType: String? = nil
    ) -> Bool {
        guard let currentUserId, !currentUserId.isEmpty else { return false }
        if let ownerId, ownerId != currentUserId { return false }
        guard asset.type == .image, asset.livePhotoVideoId == nil else { return false }
        if projectionType?.uppercased() == "EQUIRECTANGULAR" { return false }
        let name = asset.originalFileName.lowercased()
        if [".gif", ".svg", ".insp"].contains(where: name.hasSuffix) { return false }
        let mime = originalMimeType?.lowercased() ?? ""
        if ["image/gif", "image/svg+xml"].contains(mime) { return false }
        return true
    }

    /// Klemmt Breitengrad auf `-90…90` und wickelt Längengrad (z. B. aus MapKit) auf `-180…180`.
    static func normalizedCoordinate(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
        let lat = latitude.isFinite ? min(90, max(-90, latitude)) : 0
        guard longitude.isFinite else { return (lat, 0) }
        let wrapped = (longitude + 180).truncatingRemainder(dividingBy: 360)
        var lon = (wrapped < 0 ? wrapped + 360 : wrapped) - 180
        if lon == -180 && longitude > 0 {
            lon = 180
        }
        if lon == 0 {
            lon = 0
        }
        return (lat, lon)
    }

    /// Die vom Server vergebenen Kennungen der bestehenden Bearbeitungen.
    ///
    /// Gebraucht für den Fall „zurück auf 0°": Eine **leere** Liste lehnt
    /// `PUT /edits` mit HTTP 400 ab (am 06.09.2026 gemessen, als die vierte Drehung
    /// scheiterte). Die letzte Bearbeitung muss also einzeln gelöscht werden, statt sie
    /// wegzulassen.
    static func editIds(in edits: [[String: Any]]) -> [String] {
        edits.compactMap { $0["id"] as? String }
    }

    /// Auf 0…<360 gebracht; `truncatingRemainder` allein liefert für negative Winkel
    /// negative Ergebnisse, und −90 wäre als Zustand nicht dasselbe wie 270.
    static func normalized(_ angle: Double) -> Double {
        let rest = angle.truncatingRemainder(dividingBy: 360)
        let positive = rest < 0 ? rest + 360 : rest
        return positive == 0 || positive == 360 ? 0 : positive
    }

    // MARK: - Private Helfer

    private static func number(_ value: Any?) -> Double? {
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        if let nsNumber = value as? NSNumber { return nsNumber.doubleValue }
        return nil
    }

    private static func stripIds(in edits: [[String: Any]]) -> [[String: Any]] {
        edits.map { edit in
            var kopie = edit
            kopie.removeValue(forKey: "id")
            return kopie
        }
    }

    private static func cropStep(rect: CGRect, width: Int, height: Int) -> [String: Any]? {
        guard width > 0, height > 0, !rect.isNull, !rect.isInfinite else { return nil }
        let standardized = rect.standardized
        let tolerance = 0.0005
        if standardized.minX <= tolerance,
           standardized.minY <= tolerance,
           standardized.maxX >= 1 - tolerance,
           standardized.maxY >= 1 - tolerance {
            return nil
        }
        let clipped = standardized.intersection(wholePicture)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width > 0, clipped.height > 0 else {
            return nil
        }
        let left = min(max(0, Int(clipped.minX * Double(width))), width - 1)
        let top = min(max(0, Int(clipped.minY * Double(height))), height - 1)
        let cropWidth = min(width - left, max(1, Int((clipped.width * Double(width)).rounded())))
        let cropHeight = min(height - top, max(1, Int((clipped.height * Double(height)).rounded())))
        return [
            "action": cropAction,
            "parameters": [
                "x": left,
                "y": top,
                "width": cropWidth,
                "height": cropHeight,
            ],
        ]
    }
}
