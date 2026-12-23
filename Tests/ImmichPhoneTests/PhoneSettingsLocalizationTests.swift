import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneSettingsLocalization")
struct PhoneSettingsLocalizationTests {

    private static func germanStringsBundle() -> Bundle? {
        if let path = Bundle.main.path(forResource: "de", ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        if let bundle = Bundle(for: PhoneColorwayStore.self).path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)) {
            return bundle
        }
        return nil
    }

    @Test("Neue Settings-, Colorway-, HDR- und Suchindex-Keys haben echte deutsche Übersetzungen")
    func germanTranslationsPresent() throws {
        let deBundle = try #require(Self.germanStringsBundle(), "de.lproj Bundle nicht gefunden")

        let requiredKeys: [String] = [
            "Library & Storage",
            "Search & Places",
            "Import & Files",
            "About",
            "Connection",
            "Colorway & App Icon",
            "Navigation & Grid",
            "Playback",
            "Places Catalog",
            "Local Search Index",
            "On",
            "Off",
            "Index active",
            "Colorway",
            "Match App Icon",
            "Coral",
            "Peach",
            "Turquoise",
            "Denim",
            "Graphite",
            "HDR Photos (EDR)",
            "Local People & Places Index",
            "Rebuild Search Index",
            "Not built yet.",
            "HDR / SDR comparison",
            "Double tap to toggle HDR display for this photo."
        ]

        let sentinel = "__MISSING_DE__"
        for key in requiredKeys {
            let localized = deBundle.localizedString(forKey: key, value: sentinel, table: nil)
            #expect(localized != sentinel, "Fehlende DE-Übersetzung für '\(key)'")
            #expect(localized != key, "DE-Übersetzung für '\(key)' entspricht noch dem englischen Quelltext")
        }
    }
}
