import SwiftUI

/// Kompaktes Monospace-Format-Badge (`RAW`, `DNG`, `JXL`, `HDR`, `LIVE`, `4K`)
/// im Stil eines Kamera-Datenblatts. Bewusst ohne AppKit, damit es unter iOS
/// und macOS identisch funktioniert.
struct MediaSpecBadgePill: View {
    let label: String
    let style: MediaSpecBadge.Style
    var compact: Bool = false
    var onDarkBackdrop: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    init(badge: MediaSpecBadge, compact: Bool = false, onDarkBackdrop: Bool = false) {
        self.label = badge.label
        self.style = badge.style
        self.compact = compact
        self.onDarkBackdrop = onDarkBackdrop
    }

    init(label: String, style: MediaSpecBadge.Style, compact: Bool = false, onDarkBackdrop: Bool = false) {
        self.label = label
        self.style = style
        self.compact = compact
        self.onDarkBackdrop = onDarkBackdrop
    }

    private var usesDarkPalette: Bool {
        onDarkBackdrop || colorScheme == .dark
    }

    private var goldAccent: Color {
        usesDarkPalette
            ? Color(red: 1.0, green: 0.824, blue: 0.247)   // #FFD23F
            : Color(red: 0.722, green: 0.478, blue: 0.0)   // #B87A00
    }

    private var foregroundColor: Color {
        switch style {
        case .accentGold:
            return goldAccent
        case .filled:
            return onDarkBackdrop ? .white : .primary
        case .outlined:
            return onDarkBackdrop ? .white.opacity(0.92) : .secondary
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .accentGold:
            return onDarkBackdrop
                ? Color.black.opacity(0.55)
                : goldAccent.opacity(usesDarkPalette ? 0.16 : 0.12)
        case .filled:
            return onDarkBackdrop
                ? Color.black.opacity(0.55)
                : Color.primary.opacity(0.09)
        case .outlined:
            return onDarkBackdrop
                ? Color.black.opacity(0.45)
                : Color.clear
        }
    }

    private var borderColor: Color {
        switch style {
        case .accentGold:
            return goldAccent.opacity(usesDarkPalette ? 0.75 : 0.65)
        case .filled:
            return onDarkBackdrop
                ? Color.white.opacity(0.28)
                : Color.primary.opacity(0.14)
        case .outlined:
            return onDarkBackdrop
                ? Color.white.opacity(0.45)
                : Color.primary.opacity(0.24)
        }
    }

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: compact ? 9 : 10, weight: .bold, design: .monospaced))
            .tracking(0.6)
            .textCase(.uppercase)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 5 : 6.5)
            .padding(.vertical, compact ? 2 : 3)
            .background(
                backgroundColor,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }
}
