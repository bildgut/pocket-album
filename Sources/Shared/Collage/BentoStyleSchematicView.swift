import SwiftUI

extension BentoDesignStyle {
    /// Stile für mehrere Fotos (Collagen & Serien).
    static var collageStyles: [BentoDesignStyle] {
        [.bento, .lookbook, .overlayCard, .halfFrame, .scrapbook, .contactSheet, .cinemaStrip, .carousel]
    }

    /// Stile mit Fokus auf das Hero-Foto (funktioniert mit 1 Foto oder zum Durchschalten aus 2–9 Fotos).
    static var heroStyles: [BentoDesignStyle] {
        [.galleryFrame, .editorialCover, .colorSwatch, .analog35mm, .analog120]
    }

    /// Kompaktes Ein-Wort-Label für visuelle Mini-Karten.
    var compactName: String {
        switch self {
        case .bento: return "Bento"
        case .galleryFrame: return "EXIF"
        case .editorialCover: return "Magazin"
        case .colorSwatch: return "Palette"
        case .analog35mm: return "35mm"
        case .analog120: return "120"
        case .halfFrame: return "Half-Frame"
        case .contactSheet: return "Kontakt"
        case .cinemaStrip: return "Kino"
        case .lookbook: return "Lookbook"
        case .overlayCard: return "PiP"
        case .scrapbook: return "Sofortbild"
        case .carousel: return "Carousel"
        }
    }
}

/// Plattformneutrale, gestochen scharfe `Canvas`-Mini-Schemata für alle 10 `BentoDesignStyle`-Modi.
///
/// Bewusst ohne `Theme`- oder `AppKit`-Abhängigkeit, damit `ImmichMac`, `ImmichPhone`,
/// `ImmichShared` und `PocketAlbumMessages` diese Komponente direkt teilen können.
struct BentoStyleSchematicView: View {
    let style: BentoDesignStyle
    let isSelected: Bool
    var accentColor: Color = .accentColor

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let frameRect = CGRect(x: 1, y: 1, width: w - 2, height: h - 2)
            let framePath = Path(roundedRect: frameRect, cornerRadius: 5)

            let bgColor: Color = switch style {
            case .analog35mm, .analog120, .halfFrame, .contactSheet, .cinemaStrip:
                Color(white: 0.14)
            default:
                isSelected ? accentColor.opacity(0.14) : Color.primary.opacity(0.06)
            }
            let blockFill: Color = switch style {
            case .analog35mm, .analog120, .halfFrame, .contactSheet, .cinemaStrip:
                Color.white.opacity(0.74)
            default:
                isSelected ? accentColor.opacity(0.88) : Color.primary.opacity(0.36)
            }
            let subtleFill: Color = switch style {
            case .analog35mm, .analog120, .halfFrame, .contactSheet, .cinemaStrip:
                Color.white.opacity(0.42)
            default:
                isSelected ? accentColor.opacity(0.55) : Color.primary.opacity(0.20)
            }

            context.fill(framePath, with: .color(bgColor))
            context.stroke(
                framePath,
                with: .color(isSelected ? accentColor : Color.primary.opacity(0.18)),
                lineWidth: isSelected ? 1.2 : 0.7
            )

            switch style {
            case .bento:
                let r1 = CGRect(x: 5, y: 5, width: w * 0.50, height: h * 0.44)
                let r2 = CGRect(x: r1.maxX + 2.5, y: 5, width: w - r1.maxX - 7.5, height: h * 0.21)
                let r3 = CGRect(x: r1.maxX + 2.5, y: r2.maxY + 2, width: w - r1.maxX - 7.5, height: h * 0.21)
                let r4 = CGRect(x: 5, y: r1.maxY + 2.5, width: w * 0.34, height: h - r1.maxY - 7.5)
                let r5 = CGRect(x: r4.maxX + 2.5, y: r1.maxY + 2.5, width: w - r4.maxX - 7.5, height: h - r1.maxY - 7.5)
                for (idx, r) in [r1, r2, r3, r4, r5].enumerated() {
                    context.fill(Path(roundedRect: r, cornerRadius: 2), with: .color(idx == 0 ? blockFill : subtleFill))
                }

            case .galleryFrame:
                let mat = CGRect(x: 7, y: 5, width: w - 14, height: h - 14)
                context.fill(Path(roundedRect: mat, cornerRadius: 1.5), with: .color(blockFill))
                let line1 = CGRect(x: 7, y: h - 7, width: w * 0.38, height: 1.8)
                let line2 = CGRect(x: w - 7 - w * 0.26, y: h - 7, width: w * 0.26, height: 1.8)
                context.fill(Path(line1), with: .color(subtleFill))
                context.fill(Path(line2), with: .color(subtleFill))

            case .editorialCover:
                let full = CGRect(x: 3.5, y: 3.5, width: w - 7, height: h - 7)
                context.fill(Path(roundedRect: full, cornerRadius: 3), with: .color(subtleFill))
                let masthead = CGRect(x: 7, y: 6.5, width: w - 14, height: 4.5)
                context.fill(Path(roundedRect: masthead, cornerRadius: 1), with: .color(blockFill))
                let subject = CGRect(x: w * 0.32, y: 9.5, width: w * 0.36, height: h - 13)
                context.fill(Path(roundedRect: subject, cornerRadius: 3), with: .color(blockFill))

            case .colorSwatch:
                let img = CGRect(x: 5, y: 5, width: w - 10, height: h - 16)
                context.fill(Path(roundedRect: img, cornerRadius: 2), with: .color(blockFill))
                let gap: CGFloat = 2
                let chipW = (w - 10 - gap * 4) / 5
                let swatchColors: [Color] = [.orange, .yellow, .teal, .indigo, .pink]
                for idx in 0..<5 {
                    let chip = CGRect(x: 5 + CGFloat(idx) * (chipW + gap), y: h - 8.5, width: chipW, height: 4)
                    context.fill(Path(roundedRect: chip, cornerRadius: 1), with: .color(swatchColors[idx].opacity(0.85)))
                }

            case .analog35mm:
                let gate = CGRect(x: 5, y: 9, width: w - 10, height: h - 18)
                context.fill(Path(roundedRect: gate, cornerRadius: 1), with: .color(blockFill))
                for col in 0..<5 {
                    let hx = 6.5 + CGFloat(col) * ((w - 13) / 4.4)
                    let topH = CGRect(x: hx, y: 4, width: 3.4, height: 3.2)
                    let botH = CGRect(x: hx, y: h - 7.2, width: 3.4, height: 3.2)
                    context.fill(Path(roundedRect: topH, cornerRadius: 0.8), with: .color(Color.white.opacity(0.85)))
                    context.fill(Path(roundedRect: botH, cornerRadius: 0.8), with: .color(Color.white.opacity(0.85)))
                }

            case .analog120:
                let gate = CGRect(x: 7, y: 6, width: w - 14, height: h - 12)
                context.fill(Path(roundedRect: gate, cornerRadius: 1), with: .color(blockFill))
                let notch1 = CGRect(x: 5.5, y: h * 0.34, width: 2, height: 2.4)
                let notch2 = CGRect(x: 5.5, y: h * 0.60, width: 2, height: 2.4)
                context.fill(Path(notch1), with: .color(blockFill))
                context.fill(Path(notch2), with: .color(blockFill))

            case .halfFrame:
                let halfW = (w - 13) / 2
                let g1 = CGRect(x: 5, y: 9, width: halfW, height: h - 18)
                let g2 = CGRect(x: g1.maxX + 3, y: 9, width: halfW, height: h - 18)
                context.fill(Path(roundedRect: g1, cornerRadius: 1), with: .color(blockFill))
                context.fill(Path(roundedRect: g2, cornerRadius: 1), with: .color(subtleFill))
                for col in 0..<5 {
                    let hx = 6.5 + CGFloat(col) * ((w - 13) / 4.4)
                    let topH = CGRect(x: hx, y: 4, width: 3.4, height: 3.2)
                    let botH = CGRect(x: hx, y: h - 7.2, width: 3.4, height: 3.2)
                    context.fill(Path(roundedRect: topH, cornerRadius: 0.8), with: .color(Color.white.opacity(0.85)))
                    context.fill(Path(roundedRect: botH, cornerRadius: 0.8), with: .color(Color.white.opacity(0.85)))
                }

            case .lookbook:
                let hero = CGRect(x: 5, y: 5, width: w * 0.50, height: h * 0.56)
                context.fill(Path(roundedRect: hero, cornerRadius: 1.5), with: .color(blockFill))
                context.fill(Path(CGRect(x: hero.maxX + 3, y: 6, width: w - hero.maxX - 8, height: 2.5)), with: .color(blockFill))
                context.fill(Path(CGRect(x: hero.maxX + 3, y: 11, width: w - hero.maxX - 11, height: 1.8)), with: .color(subtleFill))
                let bot = CGRect(x: 5, y: hero.maxY + 2.5, width: w - 10, height: h - hero.maxY - 7.5)
                context.fill(Path(roundedRect: bot, cornerRadius: 1.5), with: .color(subtleFill))

            case .overlayCard:
                let bg = CGRect(x: 4, y: 4, width: w - 8, height: h - 8)
                context.fill(Path(roundedRect: bg, cornerRadius: 2.5), with: .color(subtleFill))
                let pip = CGRect(x: w * 0.46, y: h * 0.38, width: w * 0.42, height: h * 0.48)
                context.fill(Path(roundedRect: pip, cornerRadius: 2), with: .color(blockFill))
                context.stroke(Path(roundedRect: pip, cornerRadius: 2), with: .color(Color.white.opacity(0.85)), lineWidth: 1.1)

            case .contactSheet:
                let cw = (w - 13) / 2
                let ch = (h - 14) / 2
                for row in 0..<2 {
                    for col in 0..<2 {
                        let r = CGRect(x: 5 + CGFloat(col) * (cw + 3), y: 5.5 + CGFloat(row) * (ch + 3), width: cw, height: ch)
                        context.fill(Path(roundedRect: r, cornerRadius: 1), with: .color(row == 0 && col == 0 ? blockFill : subtleFill))
                        if row == 0 && col == 0 {
                            context.stroke(Path(ellipseIn: r.insetBy(dx: -1.5, dy: -1.5)), with: .color(Color(red: 0.88, green: 0.30, blue: 0.22)), lineWidth: 1.4)
                        }
                    }
                }

            case .cinemaStrip:
                let barH = (h - 14) / 3
                for row in 0..<3 {
                    let r = CGRect(x: 5, y: 4.5 + CGFloat(row) * (barH + 2.5), width: w - 10, height: barH)
                    context.fill(Path(roundedRect: r, cornerRadius: 1), with: .color(blockFill))
                }

            case .scrapbook:
                let card1 = CGRect(x: 6, y: 6, width: w * 0.44, height: h * 0.56)
                let card2 = CGRect(x: w * 0.44, y: 8, width: w * 0.44, height: h * 0.56)
                let card3 = CGRect(x: w * 0.26, y: h * 0.36, width: w * 0.48, height: h * 0.56)
                for (idx, r) in [card1, card2, card3].enumerated() {
                    let angle: Angle = idx == 0 ? .degrees(-6) : (idx == 1 ? .degrees(5) : .degrees(-2))
                    var tCtx = context
                    tCtx.translateBy(x: r.midX, y: r.midY)
                    tCtx.rotate(by: angle)
                    tCtx.translateBy(x: -r.midX, y: -r.midY)
                    let p = Path(roundedRect: r, cornerRadius: 1.5)
                    tCtx.fill(p, with: .color(idx == 2 ? blockFill : subtleFill))
                    tCtx.stroke(p, with: .color(Color.white.opacity(0.6)), lineWidth: 0.8)
                }

            case .carousel:
                let sw = (w - 10) / 3
                for i in 0..<3 {
                    let r = CGRect(x: 4 + CGFloat(i) * (sw + 1), y: 5, width: sw - 0.5, height: h - 10)
                    context.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(i == 0 ? blockFill : subtleFill))
                }
                let bridge = CGRect(x: w * 0.20, y: 8, width: w * 0.38, height: h - 16)
                context.fill(Path(roundedRect: bridge, cornerRadius: 1.5), with: .color(blockFill))
            }
        }
        .frame(width: 44, height: 32)
        .accessibilityHidden(true)
    }
}
