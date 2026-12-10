import SwiftUI

// MARK: - App Theme

/// Centralised accent color for the entire app.
/// Change the single `accent` value here to re-skin the app.
enum Theme {

    // ── Accent ───────────────────────────────────────────────
    // A warm gold inspired by the app icon.
    // Swap this one value to change every tinted element app-wide.

    /// SwiftUI accent color — use in `.foregroundStyle()`, `.tint()`, overlays, etc.
    static let accent = Color(hue: 0.12, saturation: 0.65, brightness: 0.92)

    /// Dunkler Kontrasttext für gefüllte `Theme.accent`-Flächen (> 12:1 Kontrast).
    static let onAccent = Color(red: 0.10, green: 0.086, blue: 0.063)

    /// Kontrastgeprüfte Akzentfarbe für Text, Icons und Rahmen je Erscheinungsbild.
    static func adaptiveAccent(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard
    ) -> Color {
        switch (colorScheme, contrast) {
        case (.dark, .increased):
            return Color(red: 0.97, green: 0.80, blue: 0.36)
        case (.dark, _):
            return accent
        case (.light, .increased):
            return Color(red: 0.48, green: 0.31, blue: 0.0)
        case (.light, _):
            return Color(red: 0.60, green: 0.42, blue: 0.0)
        @unknown default:
            return accent
        }
    }

    /// SwiftUI favorite color — use for stars and favorite toggles.
    static let favorite = Color.yellow
}
