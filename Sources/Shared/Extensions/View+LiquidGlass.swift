import SwiftUI

// MARK: - Liquid Glass Extension (macOS 26+ / iOS 26+)

extension View {
    /// Applies the modern Liquid Glass effect on macOS 26+ / iOS 26+ for floating controls and toasts.
    /// Full-bleed overlays (`cornerRadius <= 0`) keep a material background instead of glass.
    @ViewBuilder
    func glassEffectWithFallback(
        cornerRadius: CGFloat = 12,
        fallbackMaterial: Material = .ultraThinMaterial,
        interactive: Bool = false
    ) -> some View {
        if cornerRadius <= 0 {
            // Vollflächige Abdeckung (z. B. Erst-Sync-Overlay): Material, kein Glass – Glass ist für schwebende Bedienelemente.
            self.background(fallbackMaterial)
        } else {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: .rect(cornerRadius: cornerRadius))
        }
    }
}
