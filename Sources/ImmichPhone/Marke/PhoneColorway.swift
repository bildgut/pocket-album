import SwiftUI
import UIKit

/// Kuratierte Marken-Colorways für Pocket Album — inspiriert vom „Make it Yours“-
/// Gedanken aus Not Boring !Camera, verankert in der bestehenden Markenpalette.
/// Foto-Hintergründe bleiben bewusst neutral; nur Akzente und optional das
/// App-Icon wechseln mit.
enum PhoneColorway: String, CaseIterable, Identifiable, Sendable {
    case koralle
    case pfirsich
    case tuerkis
    case jeans
    case graphit

    struct SymbolPalette: Sendable {
        let bgStart: Color
        let bgEnd: Color
        let card1: Color
        let card1Inner: Color
        let card2: Color
        let pocket: Color
        let pocketTrim: Color
        let stitch: Color
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .koralle: return String(localized: "Coral")
        case .pfirsich: return String(localized: "Peach")
        case .tuerkis: return String(localized: "Turquoise")
        case .jeans: return String(localized: "Denim")
        case .graphit: return String(localized: "Graphite")
        }
    }

    /// `nil` steht für das primäre App-Icon (`Resources/PocketAlbum.icon`).
    var alternateIconName: String? {
        switch self {
        case .koralle: return nil
        case .pfirsich: return "PocketAlbumPfirsich"
        case .tuerkis: return "PocketAlbumTuerkis"
        case .jeans: return "PocketAlbumJeans"
        case .graphit: return "PocketAlbumGraphit"
        }
    }

    var accent: Color {
        Color(uiColor: UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            switch self {
            case .koralle:
                return dark
                    ? UIColor(red: 1.0, green: 0.416, blue: 0.584, alpha: 1)   // #FF6A95
                    : UIColor(red: 1.0, green: 0.239, blue: 0.467, alpha: 1)   // #FF3D77
            case .pfirsich:
                return dark
                    ? UIColor(red: 1.0, green: 0.522, blue: 0.400, alpha: 1)   // #FF8566
                    : UIColor(red: 0.886, green: 0.329, blue: 0.208, alpha: 1) // #E25435
            case .tuerkis:
                return dark
                    ? UIColor(red: 0.208, green: 0.831, blue: 0.776, alpha: 1) // #35D4C6
                    : UIColor(red: 0.059, green: 0.608, blue: 0.557, alpha: 1) // #0F9B8E
            case .jeans:
                return dark
                    ? UIColor(red: 0.392, green: 0.545, blue: 1.0, alpha: 1)   // #648BFF
                    : UIColor(red: 0.114, green: 0.247, blue: 0.733, alpha: 1) // #1D3FBB
            case .graphit:
                return dark
                    ? UIColor(red: 0.898, green: 0.898, blue: 0.918, alpha: 1) // #E5E5EA
                    : UIColor(red: 0.173, green: 0.173, blue: 0.180, alpha: 1) // #2C2C2E
            }
        })
    }

    var symbolPalette: SymbolPalette {
        switch self {
        case .koralle:
            return SymbolPalette(
                bgStart: Marke.pfirsich,
                bgEnd: Marke.koralle,
                card1: Marke.sonne,
                card1Inner: Color(red: 1.0, green: 0.549, blue: 0.259),
                card2: Marke.tuerkis,
                pocket: Marke.jeans,
                pocketTrim: Color(red: 0.165, green: 0.333, blue: 0.878),
                stitch: Marke.sonne
            )
        case .pfirsich:
            return SymbolPalette(
                bgStart: Color(red: 1.0, green: 0.706, blue: 0.412),
                bgEnd: Color(red: 0.886, green: 0.329, blue: 0.208),
                card1: Color(red: 1.0, green: 0.922, blue: 0.710),
                card1Inner: Color(red: 0.961, green: 0.561, blue: 0.349),
                card2: Color(red: 0.208, green: 0.678, blue: 0.651),
                pocket: Color(red: 0.239, green: 0.184, blue: 0.176),
                pocketTrim: Color(red: 0.369, green: 0.278, blue: 0.263),
                stitch: Color(red: 1.0, green: 0.784, blue: 0.380)
            )
        case .tuerkis:
            return SymbolPalette(
                bgStart: Color(red: 0.251, green: 0.835, blue: 0.776),
                bgEnd: Color(red: 0.059, green: 0.514, blue: 0.541),
                card1: Color(red: 1.0, green: 0.859, blue: 0.353),
                card1Inner: Color(red: 1.0, green: 0.580, blue: 0.380),
                card2: Color(red: 0.855, green: 0.961, blue: 0.945),
                pocket: Color(red: 0.071, green: 0.243, blue: 0.314),
                pocketTrim: Color(red: 0.125, green: 0.349, blue: 0.431),
                stitch: Color(red: 1.0, green: 0.859, blue: 0.353)
            )
        case .jeans:
            return SymbolPalette(
                bgStart: Color(red: 0.286, green: 0.486, blue: 0.980),
                bgEnd: Color(red: 0.090, green: 0.180, blue: 0.529),
                card1: Color(red: 1.0, green: 0.824, blue: 0.247),
                card1Inner: Color(red: 1.0, green: 0.478, blue: 0.349),
                card2: Color(red: 0.533, green: 0.831, blue: 0.961),
                pocket: Color(red: 0.075, green: 0.125, blue: 0.282),
                pocketTrim: Color(red: 0.145, green: 0.220, blue: 0.451),
                stitch: Color(red: 0.988, green: 0.773, blue: 0.239)
            )
        case .graphit:
            return SymbolPalette(
                bgStart: Color(red: 0.278, green: 0.278, blue: 0.298),
                bgEnd: Color(red: 0.106, green: 0.106, blue: 0.118),
                card1: Color(red: 0.878, green: 0.878, blue: 0.894),
                card1Inner: Color(red: 0.565, green: 0.565, blue: 0.592),
                card2: Color(red: 0.690, green: 0.690, blue: 0.718),
                pocket: Color(red: 0.071, green: 0.071, blue: 0.078),
                pocketTrim: Color(red: 0.196, green: 0.196, blue: 0.212),
                stitch: Color(red: 0.922, green: 0.922, blue: 0.937)
            )
        }
    }
}

/// Verwaltet den gewählten Colorway sowie die optionale Kopplung ans App-Icon.
@MainActor
@Observable
final class PhoneColorwayStore {
    static let defaultsKey = "appearance.colorway"
    static let syncIconDefaultsKey = "appearance.colorwaySyncIcon"

    static let shared = PhoneColorwayStore()

    private let defaults: UserDefaults

    var active: PhoneColorway
    var syncAppIcon: Bool

    init(defaults: UserDefaults = AppEnvironment.defaults) {
        self.defaults = defaults
        let raw = defaults.string(forKey: Self.defaultsKey) ?? PhoneColorway.koralle.rawValue
        self.active = PhoneColorway(rawValue: raw) ?? .koralle
        if defaults.object(forKey: Self.syncIconDefaultsKey) == nil {
            self.syncAppIcon = true
        } else {
            self.syncAppIcon = defaults.bool(forKey: Self.syncIconDefaultsKey)
        }
    }

    func select(_ colorway: PhoneColorway, applyIcon: Bool = true) {
        active = colorway
        defaults.set(colorway.rawValue, forKey: Self.defaultsKey)
        if applyIcon && syncAppIcon {
            applyAlternateIcon(for: colorway)
        }
    }

    func setSyncAppIcon(_ enabled: Bool) {
        syncAppIcon = enabled
        defaults.set(enabled, forKey: Self.syncIconDefaultsKey)
        if enabled {
            applyAlternateIcon(for: active)
        }
    }

    private func applyAlternateIcon(for colorway: PhoneColorway) {
        guard !AppEnvironment.isRunningTests else { return }
        let app = UIApplication.shared
        guard app.supportsAlternateIcons else { return }
        let target = colorway.alternateIconName
        guard app.alternateIconName != target else { return }
        app.setAlternateIconName(target) { error in
            if let error {
                AppLogger.library.error("App-Icon-Wechsel fehlgeschlagen (\(target ?? "primary", privacy: .public)): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
