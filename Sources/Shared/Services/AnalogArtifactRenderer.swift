import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import CoreText
import Foundation

// MARK: - AnalogArtifactRenderer

/// Wendet physikalische Dunkelkammer-Effekte (Halation, Light Leak, Filmrahmen, Datumsstempel)
/// auf CIImages und CGImages an. Funktioniert plattformübergreifend (macOS & iOS).
public enum AnalogArtifactRenderer {

    /// Wendet die CoreImage-basierten Bildeffekte (Halation & Light Leak) auf ein Bild an.
    public static func apply(
        to image: CIImage,
        params: AnalogArtifactParams,
        scale: CGFloat
    ) -> CIImage {
        guard !params.isIdentity else { return image }
        var img = image

        if params.halation > 0 {
            img = applyHalation(to: img, strength: params.halation, scale: scale)
        }

        if params.lightLeak > 0 {
            img = applyLightLeak(to: img, strength: params.lightLeak)
        }

        return img
    }

    // MARK: - Halation (CineStill-Lichthöfe)

    /// Simuliert das diffuse rote Überstrahlen an harten Kontrast- und Lichtkanten,
    /// wie es bei analogem Film ohne Lichthofschutzschicht (Remjet) auftritt.
    public static func applyHalation(
        to image: CIImage,
        strength: Double,
        scale: CGFloat
    ) -> CIImage {
        guard strength > 0 else { return image }
        let extent = image.extent

        // 1. Lichter isolieren (Schwellenwert für helle Reflexe und Kanten)
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = image
        clamp.minComponents = CIVector(x: 0.65, y: 0.65, z: 0.65, w: 0.0)
        clamp.maxComponents = CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0)
        guard let highlights = clamp.outputImage else { return image }

        // 2. In warmes CineStill-Orange/Rot einfärben
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = highlights
        matrix.rVector = CIVector(x: 1.0, y: 0.0, z: 0.0, w: 0.0)
        matrix.gVector = CIVector(x: 0.18, y: 0.0, z: 0.0, w: 0.0)
        matrix.bVector = CIVector(x: 0.04, y: 0.0, z: 0.0, w: 0.0)
        matrix.aVector = CIVector(x: 0.0, y: 0.0, z: 0.0, w: 1.0)
        guard let redGlow = matrix.outputImage else { return image }

        // 3. Weichzeichnen des roten Streulichts
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = redGlow
        let radius = max(2.0, 14.0 * (strength / 50.0) * Double(scale))
        blur.radius = Float(radius)
        guard let blurred = blur.outputImage?.cropped(to: extent) else { return image }

        // 4. Stärke gewichten und per Screen/Addition auf das Original mischen
        let alphaScale = CGFloat(min(1.0, strength / 100.0 * 1.2))
        let alphaFilter = CIFilter.colorMatrix()
        alphaFilter.inputImage = blurred
        alphaFilter.rVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        alphaFilter.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        alphaFilter.bVector = CIVector(x: 0, y: 0, z: 1, w: 0)
        alphaFilter.aVector = CIVector(x: 0, y: 0, z: 0, w: alphaScale)
        guard let weightedGlow = alphaFilter.outputImage else { return image }

        let blend = CIFilter.screenBlendMode()
        blend.inputImage = weightedGlow
        blend.backgroundImage = image
        return blend.outputImage?.cropped(to: extent) ?? image
    }

    // MARK: - Light Leak (Lichteinfall)

    /// Erzeugt einen warmen, organischen Lichteinfall an einer Bildecke.
    public static func applyLightLeak(
        to image: CIImage,
        strength: Double
    ) -> CIImage {
        guard strength > 0 else { return image }
        let extent = image.extent

        let intensity = CGFloat(min(1.0, strength / 100.0))
        let center = CGPoint(x: extent.minX + extent.width * 0.1, y: extent.maxY - extent.height * 0.05)
        let radius = Float(max(extent.width, extent.height) * 0.65)

        let gradient = CIFilter.radialGradient()
        gradient.center = center
        gradient.radius0 = 0.0
        gradient.radius1 = radius
        gradient.color0 = CIColor(red: 1.0, green: 0.42, blue: 0.08, alpha: intensity * 0.75)
        gradient.color1 = CIColor(red: 0.9, green: 0.15, blue: 0.02, alpha: 0.0)

        guard let leak = gradient.outputImage?.cropped(to: extent) else { return image }

        let blend = CIFilter.screenBlendMode()
        blend.inputImage = leak
        blend.backgroundImage = image
        return blend.outputImage?.cropped(to: extent) ?? image
    }

    // MARK: - Film Frame & Date Stamp Compositing (CoreGraphics)

    /// Rendert ein Bild mit dem gewählten analogen Filmrahmen und optionalem Datumsstempel
    public static func compositeFrame(
        image: CGImage,
        style: FilmFrameStyle,
        dateStampText: String? = nil,
        dateStyle: DateStampStyle = .amber90s
    ) -> CGImage? {
        guard style != .none || dateStampText != nil else { return image }

        let inputSize = CGSize(width: image.width, height: image.height)
        let canvasSize = style.canvasSize(for: inputSize)

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: Int(canvasSize.width),
            height: Int(canvasSize.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // 1. Hintergrund zeichnen je nach Rahmen
        drawFrameBackground(into: ctx, size: canvasSize, style: style)

        // 2. Foto im Rahmen platzieren (bei Negativ-Scan mit zarter Film-Gate-Maske)
        let imageRect = imagePlacementRect(for: inputSize, in: canvasSize, style: style)
        drawImageInFilmGate(ctx: ctx, image: image, rect: imageRect, style: style)

        // 3. Rahmendetails (Perforationslöcher, Filmrand-Belichtungsmarken, V-Kerben)
        drawFrameDecorations(into: ctx, canvasSize: canvasSize, imageRect: imageRect, style: style)

        // 4. 90er-Jahre Datumsstempel einbrennen
        if let text = dateStampText, !text.isEmpty {
            drawDateStamp(into: ctx, text: text, in: imageRect, style: dateStyle)
        }

        return ctx.makeImage()
    }

    // MARK: - Testbare Geometrie-Helfer für Filmrahmen

    public struct SprocketGeometry: Equatable, Sendable {
        public let holeSize: CGSize
        public let rectsTop: [CGRect]
        public let rectsBottom: [CGRect]
    }

    /// Berechnet symmetrisch zentrierte 35mm-KS-Perforationslöcher (breiter als hoch),
    /// abgeleitet aus der Perforationsrandhöhe — damit auch Hochkant-Fotos niemals
    /// gestreckte „Gitterstäbe“ bekommen.
    public static func sprocketGeometry(canvasSize: CGSize, imageRect: CGRect) -> SprocketGeometry {
        let borderY = max(1, (canvasSize.height - imageRect.height) * 0.5)
        let holeH = borderY * 0.42
        let holeW = holeH * 1.38
        let pitch = holeW * 1.82
        let usableWidth = max(holeW, canvasSize.width - holeW * 0.6)
        let count = max(4, Int(floor((usableWidth - holeW) / pitch)) + 1)
        let totalSpan = CGFloat(count - 1) * pitch + holeW
        let startX = (canvasSize.width - totalSpan) * 0.5

        let topY = imageRect.maxY + borderY * 0.36
        let bottomY = borderY * 0.64 - holeH

        var top: [CGRect] = []
        var bottom: [CGRect] = []
        top.reserveCapacity(count)
        bottom.reserveCapacity(count)

        for i in 0..<count {
            let x = startX + CGFloat(i) * pitch
            top.append(CGRect(x: x, y: topY, width: holeW, height: holeH))
            bottom.append(CGRect(x: x, y: bottomY, width: holeW, height: holeH))
        }

        return SprocketGeometry(
            holeSize: CGSize(width: holeW, height: holeH),
            rectsTop: top,
            rectsBottom: bottom
        )
    }

    /// Zwei dezente, authentische nach innen zeigende Filmbühnen-Kerben am linken Bildrand.
    public static func mediumFormatNotchPaths(imageRect: CGRect, minDim: CGFloat) -> [CGPath] {
        let depth = max(3, minDim * 0.0085)
        let halfH = max(3, minDim * 0.0075)
        let yPositions = [
            imageRect.minY + imageRect.height * 0.44,
            imageRect.minY + imageRect.height * 0.56
        ]

        return yPositions.map { y in
            let path = CGMutablePath()
            // Basis leicht in der Maske verankert, damit keine Haarlinie entsteht
            path.move(to: CGPoint(x: imageRect.minX - 1, y: y - halfH))
            path.addLine(to: CGPoint(x: imageRect.minX + depth, y: y))
            path.addLine(to: CGPoint(x: imageRect.minX - 1, y: y + halfH))
            path.closeSubpath()
            return path
        }
    }

    // MARK: - Private CoreGraphics Helpers

    private static func imagePlacementRect(
        for contentSize: CGSize,
        in canvasSize: CGSize,
        style: FilmFrameStyle
    ) -> CGRect {
        switch style {
        case .none:
            return CGRect(origin: .zero, size: contentSize)
        case .sprocket35mm, .mediumFormat6x6:
            let originX = (canvasSize.width - contentSize.width) / 2
            let originY = (canvasSize.height - contentSize.height) / 2
            return CGRect(x: originX, y: originY, width: contentSize.width, height: contentSize.height)
        case .polaroid:
            let originX = (canvasSize.width - contentSize.width) / 2
            let bottomMargin = canvasSize.height - (contentSize.height + (canvasSize.height * 0.06))
            return CGRect(x: originX, y: bottomMargin, width: contentSize.width, height: contentSize.height)
        }
    }

    private static func drawImageInFilmGate(
        ctx: CGContext,
        image: CGImage,
        rect: CGRect,
        style: FilmFrameStyle
    ) {
        let minDim = min(rect.width, rect.height)
        switch style {
        case .sprocket35mm:
            let corner = max(1, minDim * 0.0035)
            ctx.saveGState()
            let gatePath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            ctx.addPath(gatePath)
            ctx.clip()
            ctx.draw(image, in: rect)
            ctx.restoreGState()

            // Zarte dunkle Innenkante, damit das Bild organisch im Negativ sitzt
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(gray: 0.02, alpha: 0.85))
            ctx.setLineWidth(max(1.0, minDim * 0.0025))
            ctx.setShadow(offset: .zero, blur: 1.5, color: CGColor(gray: 0, alpha: 0.9))
            ctx.addPath(gatePath)
            ctx.strokePath()
            ctx.restoreGState()

        case .mediumFormat6x6:
            let corner = max(1.2, minDim * 0.004)
            ctx.saveGState()
            let gatePath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            ctx.addPath(gatePath)
            ctx.clip()
            ctx.draw(image, in: rect)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(CGColor(red: 0.024, green: 0.024, blue: 0.027, alpha: 0.95))
            ctx.setLineWidth(max(1.2, minDim * 0.003))
            ctx.setShadow(offset: .zero, blur: 1.8, color: CGColor(gray: 0, alpha: 0.92))
            ctx.addPath(gatePath)
            ctx.strokePath()
            ctx.restoreGState()

        case .none, .polaroid:
            ctx.draw(image, in: rect)
        }
    }

    private static func drawFrameBackground(into ctx: CGContext, size: CGSize, style: FilmFrameStyle) {
        ctx.saveGState()
        switch style {
        case .none:
            break
        case .sprocket35mm:
            drawFilmBaseGradient(into: ctx, size: size, topHex: 0.063, bottomHex: 0.035)
            drawSubtleFilmGrain(into: ctx, size: size)
        case .mediumFormat6x6:
            // Äußerer 120-Filmträger (#131211)
            drawFilmBaseGradient(into: ctx, size: size, topHex: 0.075, bottomHex: 0.055)
            drawSubtleFilmGrain(into: ctx, size: size)
        case .polaroid:
            // Sanftes Warmweiß / Eierschalen-Karton
            ctx.setFillColor(CGColor(red: 0.96, green: 0.95, blue: 0.93, alpha: 1.0))
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        ctx.restoreGState()
    }

    private static func drawFilmBaseGradient(into ctx: CGContext, size: CGSize, topHex: CGFloat, bottomHex: CGFloat) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let colors = [
            CGColor(red: bottomHex, green: bottomHex * 0.98, blue: bottomHex * 0.95, alpha: 1.0),
            CGColor(red: topHex, green: topHex * 0.96, blue: topHex * 0.92, alpha: 1.0)
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: size.width, y: size.height),
                options: []
            )
        } else {
            ctx.setFillColor(CGColor(gray: bottomHex, alpha: 1.0))
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Deterministische, ultraleichte Film-Rebate-Mikrostruktur ohne teures CI-Rauschen.
    private static func drawSubtleFilmGrain(into ctx: CGContext, size: CGSize) {
        var state: UInt64 = 0x517cc1b727220a95
        func nextUnit() -> CGFloat {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return CGFloat(state & 0xFFFF) / 65535.0
        }

        let speckCount = min(420, max(120, Int((size.width + size.height) * 0.14)))
        for _ in 0..<speckCount {
            let x = nextUnit() * size.width
            let y = nextUnit() * size.height
            let w = 1.0 + nextUnit() * 1.6
            let alpha = 0.014 + nextUnit() * 0.022
            ctx.setFillColor(CGColor(red: 0.92, green: 0.88, blue: 0.82, alpha: alpha))
            ctx.fill(CGRect(x: x, y: y, width: w, height: 1.0))
        }
    }

    private static func drawFrameDecorations(
        into ctx: CGContext,
        canvasSize: CGSize,
        imageRect: CGRect,
        style: FilmFrameStyle
    ) {
        ctx.saveGState()
        let minDim = min(imageRect.width, imageRect.height)

        switch style {
        case .none:
            break

        case .sprocket35mm:
            let borderY = max(1, (canvasSize.height - imageRect.height) * 0.5)
            let geom = sprocketGeometry(canvasSize: canvasSize, imageRect: imageRect)
            let holeCorner = max(2.0, geom.holeSize.height * 0.22)

            // Ausgestanzte Perforationslöcher mit tiefem Bett, oberem Schatten & zarter Lichtkante
            for r in geom.rectsTop + geom.rectsBottom {
                let path = CGPath(roundedRect: r, cornerWidth: holeCorner, cornerHeight: holeCorner, transform: nil)
                ctx.saveGState()
                ctx.setFillColor(CGColor(gray: 0.14, alpha: 1.0))
                ctx.addPath(path)
                ctx.fillPath()

                // Oberer Innenschatten für Stanz-Tiefe
                ctx.addPath(path)
                ctx.clip()
                ctx.setStrokeColor(CGColor(gray: 0.0, alpha: 0.65))
                ctx.setLineWidth(max(1.5, geom.holeSize.height * 0.10))
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()

                // Hauchzarte untere Lichtkante
                ctx.saveGState()
                ctx.setStrokeColor(CGColor(gray: 1.0, alpha: 0.07))
                ctx.setLineWidth(0.75)
                let bottomEdge = PathInfo.bottomHighlight(in: r, corner: holeCorner)
                ctx.addPath(bottomEdge)
                ctx.strokePath()
                ctx.restoreGState()
            }

            // Authentische Filmrand-Belichtungsmarken zwischen Bildkante und Perforation
            let fontSize = max(7.0, min(18.0, borderY * 0.15))
            let rebateColor = CGColor(red: 0.84, green: 0.58, blue: 0.28, alpha: 0.66)
            let topBaseline = imageRect.maxY + borderY * 0.11
            let bottomBaseline = imageRect.minY - borderY * 0.25

            drawFilmEdgeText("SAFETY FILM 400", x: imageRect.minX + 4, y: topBaseline, size: fontSize, color: rebateColor, alignment: .left, in: ctx)
            drawFilmEdgeText("◀ 24A ▶", x: imageRect.midX, y: topBaseline, size: fontSize, color: rebateColor, alignment: .center, in: ctx)
            drawFilmEdgeText("5063", x: imageRect.maxX - 4, y: topBaseline, size: fontSize, color: rebateColor, alignment: .right, in: ctx)

            drawFilmEdgeText("24", x: imageRect.minX + 4, y: bottomBaseline, size: fontSize, color: rebateColor, alignment: .left, in: ctx)
            drawFilmEdgeText("▸", x: imageRect.midX, y: bottomBaseline, size: fontSize, color: rebateColor, alignment: .center, in: ctx)
            drawFilmEdgeText("24A", x: imageRect.maxX - 4, y: bottomBaseline, size: fontSize, color: rebateColor, alignment: .right, in: ctx)

        case .polaroid:
            // Leichter innerer Schlagschatten um das Foto für Tiefenwirkung
            ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 4, color: CGColor(gray: 0, alpha: 0.25))
            ctx.setStrokeColor(CGColor(gray: 0.88, alpha: 1.0))
            ctx.setLineWidth(1)
            ctx.stroke(imageRect)

        case .mediumFormat6x6:
            // Zweistufige tiefschwarze 120-Film-Maske rund um das Bild (#060607)
            let borderX = max(1, (canvasSize.width - imageRect.width) * 0.5)
            let borderY = max(1, (canvasSize.height - imageRect.height) * 0.5)
            let maskRect = imageRect.insetBy(dx: -borderX * 0.68, dy: -borderY * 0.68)
            let maskPath = CGMutablePath()
            maskPath.addRect(maskRect)
            maskPath.addRoundedRect(
                in: imageRect,
                cornerWidth: max(1.2, minDim * 0.004),
                cornerHeight: max(1.2, minDim * 0.004)
            )
            ctx.saveGState()
            ctx.setFillColor(CGColor(red: 0.024, green: 0.024, blue: 0.027, alpha: 1.0))
            ctx.addPath(maskPath)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            // Feine, authentische schwarze Filmbühnen-Kerben links NACH INNEN ins Bild
            ctx.saveGState()
            ctx.setFillColor(CGColor(red: 0.024, green: 0.024, blue: 0.027, alpha: 1.0))
            for notch in mediumFormatNotchPaths(imageRect: imageRect, minDim: minDim) {
                ctx.addPath(notch)
                ctx.fillPath()
            }
            ctx.restoreGState()

            // Dezente 120-Filmrand-Beschriftung unten mittig
            let fontSize = max(7.5, min(16.0, borderY * 0.20))
            let rebateColor = CGColor(red: 0.80, green: 0.66, blue: 0.44, alpha: 0.54)
            drawFilmEdgeText(
                "120 · SAFETY FILM 400 · 06",
                x: imageRect.midX,
                y: borderY * 0.40,
                size: fontSize,
                color: rebateColor,
                alignment: .center,
                in: ctx
            )
        }
        ctx.restoreGState()
    }

    private enum EdgeTextAlignment { case left, center, right }

    private static func drawFilmEdgeText(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        size: CGFloat,
        color: CGColor,
        alignment: EdgeTextAlignment,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
            kCTKernAttributeName: NSNumber(value: Double(size * 0.12))
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)

        let drawX: CGFloat
        switch alignment {
        case .left:   drawX = x
        case .center: drawX = x - bounds.width * 0.5
        case .right:  drawX = x - bounds.width
        }

        ctx.setShadow(offset: .zero, blur: max(1.0, size * 0.18), color: color)
        ctx.textPosition = CGPoint(x: drawX, y: y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private enum PathInfo {
        static func bottomHighlight(in rect: CGRect, corner: CGFloat) -> CGPath {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: rect.minX + corner, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - corner, y: rect.minY))
            return path
        }
    }

    private static func drawDateStamp(
        into ctx: CGContext,
        text: String,
        in imageRect: CGRect,
        style: DateStampStyle
    ) {
        ctx.saveGState()

        let rgb = style.rgbColor
        let color = CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.95)

        // Authentisches LED-Glimmen mit Schlagschatten
        ctx.setShadow(offset: .zero, blur: 5, color: CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.8))
        ctx.setFillColor(color)

        // Monospaced LED-Stil Schriftgröße relativ zur Bildgröße
        let fontSize = max(14.0, imageRect.height * 0.038)
        let fontName = "Menlo-Bold" as CFString
        let font = CTFontCreateWithName(fontName, fontSize, nil)

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)

        // Unten rechts mit Randabstand platzieren
        let marginX = imageRect.width * 0.04
        let marginY = imageRect.height * 0.04
        let posX = imageRect.maxX - bounds.width - marginX
        let posY = imageRect.minY + marginY

        ctx.textPosition = CGPoint(x: posX, y: posY)
        CTLineDraw(line, ctx)

        ctx.restoreGState()
    }
}
