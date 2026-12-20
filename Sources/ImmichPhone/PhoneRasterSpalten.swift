import SwiftUI
import UIKit

/// Spalten der Raster, abhängig von der verfügbaren Breite statt fest verdrahtet.
///
/// Mit festen 2 bzw. 3 Spalten würden die Kacheln auf dem iPad riesig. `.adaptive`
/// füllt die Zeile mit so vielen Spalten, wie der Mindestwert zulässt: auf dem
/// iPhone ergibt das dieselben 3 bzw. 2 Spalten wie vorher, auf dem iPad Air mehr.
/// Zusätzlich hält der Typ die dynamischen Pinch-Grenzen (`2...7` iPhone, `3...11` iPad)
/// samt Persistenz über `AppEnvironment.defaults`.
enum PhoneRasterSpalten {

    /// Mindestbreite einer Foto-Kachel. Auf dem iPhone (≥ 375 pt) bleibt es bei 3 Spalten.
    static let fotoMinimum: CGFloat = 120
    /// Mindestbreite einer Album-/Länderkachel. Auf dem iPhone bleibt es bei 2 Spalten.
    static let kachelMinimum: CGFloat = 160

    /// Dichtes Foto-Raster (2 pt Abstand).
    static let fotos = [GridItem(.adaptive(minimum: fotoMinimum), spacing: 2)]
    /// Kachelraster für Alben und Länder (12 pt Abstand).
    static let kacheln = [GridItem(.adaptive(minimum: kachelMinimum), spacing: 12)]

    /// Mindestbreite einer Personenzelle (Gesicht + Name). Auf dem iPhone ergibt das 4 Spalten.
    static let gesichtMinimum: CGFloat = 76
    /// Gesichterraster der Personenauswahl (12 pt Abstand).
    static let gesichter = [GridItem(.adaptive(minimum: gesichtMinimum), spacing: 12)]

    /// Wie viele Spalten SwiftUI bei `.adaptive` bildet — für Tests und Rechnungen.
    static func anzahl(breite: CGFloat, minimum: CGFloat, abstand: CGFloat) -> Int {
        guard breite >= minimum else { return 1 }
        return max(1, Int(((breite + abstand) / (minimum + abstand)).rounded(.down)))
    }

    // MARK: - Dynamische Pinch-Spalten

    static let columnsStorageKey = "phone.gridColumns"
    static let iPhoneRange: ClosedRange<Int> = 2...7
    static let iPadRange: ClosedRange<Int> = 3...11
    static let defaultColumnsIPhone = 3
    static let defaultColumnsIPad = 5

    @MainActor
    static var isPadDevice: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    static func columnsRange(isPad: Bool) -> ClosedRange<Int> {
        isPad ? iPadRange : iPhoneRange
    }

    static func defaultColumns(isPad: Bool) -> Int {
        isPad ? defaultColumnsIPad : defaultColumnsIPhone
    }

    static func clampedColumns(_ columns: Int, isPad: Bool) -> Int {
        let range = columnsRange(isPad: isPad)
        return min(max(columns, range.lowerBound), range.upperBound)
    }

    /// Effektive Spaltenzahl für die aktuelle Viewport-Größe: skaliert auf breitem
    /// iPhone-Querformat (`width > height && width >= 600`) sanft hoch, ohne die
    /// gespeicherte Hochformat-Wahl zu überschreiben.
    static func effectiveColumns(
        baseColumns: Int,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        isPad: Bool
    ) -> Int {
        let clampedBase = clampedColumns(baseColumns, isPad: isPad)
        guard !isPad, viewportWidth > viewportHeight, viewportWidth >= 600, viewportHeight > 0 else {
            return clampedBase
        }
        let scaled = Int((CGFloat(clampedBase) * (viewportWidth / viewportHeight)).rounded())
        return min(max(clampedBase + 2, scaled), iPhoneRange.upperBound)
    }

    static func savedColumns(
        isPad: Bool,
        defaults: UserDefaults = AppEnvironment.defaults
    ) -> Int {
        guard let raw = defaults.object(forKey: columnsStorageKey) as? Int, raw > 0 else {
            return defaultColumns(isPad: isPad)
        }
        return clampedColumns(raw, isPad: isPad)
    }

    @discardableResult
    static func saveColumns(
        _ columns: Int,
        isPad: Bool,
        defaults: UserDefaults = AppEnvironment.defaults
    ) -> Int {
        let clamped = clampedColumns(columns, isPad: isPad)
        defaults.set(clamped, forKey: columnsStorageKey)
        return clamped
    }

    static func gridItems(columns: Int, spacing: CGFloat = 2) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: spacing), count: max(1, columns))
    }

    static func tileSide(width: CGFloat, columns: Int, spacing: CGFloat = 2) -> CGFloat {
        let cols = max(1, columns)
        guard width > 0 else { return 1 }
        return max(1, (width - CGFloat(cols - 1) * spacing) / CGFloat(cols))
    }

    static func rowPitch(width: CGFloat, columns: Int, spacing: CGFloat = 2) -> CGFloat {
        tileSide(width: width, columns: columns, spacing: spacing) + spacing
    }
}
