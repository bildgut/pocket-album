import SwiftUI

/// AlDente-artige Inhaltskarte: dezente Füllung, Lichtkante oben links, weicher Schatten.
/// Bewusst kein `.glassEffect` – Liquid Glass ist für Bedienelemente gedacht, nicht für Inhaltsflächen.
struct GlassCardBackground: ViewModifier {
    var cornerRadius: CGFloat = 18
    var shadow: Bool = true
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let dark = colorScheme == .dark
        content.background {
            shape
                .fill(dark ? Color.white.opacity(0.07) : Color.white.opacity(0.75))
                .overlay {
                    // Innerer Glanz von oben
                    shape.fill(LinearGradient(colors: [Color.white.opacity(dark ? 0.06 : 0.25), .clear],
                                              startPoint: .top, endPoint: .center))
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: dark
                                ? [Color.white.opacity(0.38), Color.white.opacity(0.06), Color.white.opacity(0.14)]
                                : [Color.white.opacity(0.95), Color.black.opacity(0.06), Color.black.opacity(0.10)],
                            startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 1)
                }
                .shadow(
                    color: shadow ? .black.opacity(dark ? 0.35 : 0.08) : .clear,
                    radius: shadow ? (dark ? 12 : 8) : 0,
                    y: shadow ? (dark ? 6 : 3) : 0
                )
        }
    }
}

extension View {
    func glassCard(cornerRadius: CGFloat = 18, shadow: Bool = true) -> some View {
        modifier(GlassCardBackground(cornerRadius: cornerRadius, shadow: shadow))
    }
}
