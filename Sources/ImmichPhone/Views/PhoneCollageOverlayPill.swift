import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Kompaktes haptisches Feedback für den Long-Press-Einstieg und das Antippen
/// weiterer Fotos im Bento-Collage-Auswahlmodus.
@MainActor
enum PhoneCollageHaptik {
    static func startAuswahl() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    static func auswahlGeaendert() {
        #if canImport(UIKit)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }
}

/// Schwebendes Liquid-Glass-Overlay am unteren Rand für die Long-Press-Mehrfachauswahl
/// einer Bento-Collage („Bento erstellen").
struct PhoneCollageOverlayPill: View {
    var auswahl: PhoneCollageAuswahl
    var onErstellen: () -> Void

    var body: some View {
        if auswahl.istAktiv {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        auswahl.beende()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Auswahl beenden")

                VStack(alignment: .leading, spacing: 1) {
                    let zaehler = "\(auswahl.anzahl)/\(BentoCollageLimits.maxPhotos)"
                    Text(zaehler)
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                    if !auswahl.istBereitFuerCollage {
                        let hinweis = "Mind. 1 Foto"
                        Text(hinweis)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                Button(action: onErstellen) {
                    let buttonTitle = auswahl.anzahl == 1 ? "Studio öffnen" : "Bento erstellen"
                    let buttonIcon = auswahl.anzahl == 1 ? "sparkles.rectangle.stack" : "rectangle.3.group"
                    Label(buttonTitle, systemImage: buttonIcon)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            auswahl.istBereitFuerCollage ? Marke.akzent : Color.secondary.opacity(0.25),
                            in: Capsule()
                        )
                        .foregroundStyle(auswahl.istBereitFuerCollage ? .white : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(!auswahl.istBereitFuerCollage)
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .glassEffect(.regular.interactive(), in: .capsule)
            .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
