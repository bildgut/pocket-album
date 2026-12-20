import Foundation
import CoreGraphics
import CoreImage
import CoreText

/// Realistische, dunkelkammer-inspirierte CoreGraphics/CoreImage-Engine für
/// 35mm-Filmstreifen (exakte KS-1870-8-Loch-Geometrie), 120-Mittelformat (6x7 & 6x6 mit
/// Hasselblad-V-Kerben) und 35mm-Kontaktbögen mit organischem Wachsstift-Kringel.
enum BentoAnalogFilmRenderer {

    static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Deterministischer PRNG (`SplitMix64`), damit Gate-Unregelmäßigkeiten und Korn
    /// pro Foto stabil bleiben und bei Live-Vorschauen nicht flackern.
    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
        }

        init(string: String, salt: Int = 0) {
            var h: UInt64 = 14695981039346656037
            for byte in string.utf8 {
                h ^= UInt64(byte)
                h = h &* 1099511628211
            }
            h ^= UInt64(bitPattern: Int64(salt)) &* 0xBF58476D1CE4E5B9
            self.init(seed: h)
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextUnit() -> Double {
            Double(nextUInt64() >> 11) / Double(1 << 53)
        }

        mutating func nextSigned() -> Double {
            nextUnit() * 2.0 - 1.0
        }
    }

    // MARK: - Öffentliche Geometrie-Helfer (auch für Unit-Tests)

    /// Berechnet exakt 8 KS-1870-Sprocket-Holes (oben oder unten) für einen 35mm-Frame.
    static func sprocketRects35mm(
        frameSpanX: CGFloat,
        frameWidth: CGFloat,
        bandMinY: CGFloat,
        bandHeight: CGFloat,
        isTopRow: Bool
    ) -> [CGRect] {
        // Echte 35mm KS-1870 Verhältnisse bezogen auf 36 mm Frame-Breite:
        // Pitch = 4.75 mm (8 Löcher = 38.0 mm), Lochbreite = 1.98 mm, Lochhöhe = 2.80 mm.
        // Die Löcher sitzen näher am Bildfenster (ca. 0.7 mm Abstand), damit außen
        // genug Steg für Edge-Codes & DX-Barcode ohne Überlappung bleibt.
        let pitch = frameWidth * (4.75 / 36.0)
        let holeW = max(3.0, frameWidth * (1.98 / 36.0))
        let holeH = max(4.0, min(bandHeight * 0.48, frameWidth * (2.55 / 36.0)))
        let totalSpan = pitch * 7.0 + holeW
        let startX = frameSpanX + (frameWidth - totalSpan) / 2.0
        let holeY = isTopRow
            ? bandMinY + bandHeight - holeH - bandHeight * 0.11
            : bandMinY + bandHeight * 0.11

        return (0..<8).map { idx in
            CGRect(x: startX + CGFloat(idx) * pitch, y: holeY, width: holeW, height: holeH)
        }
    }

    // MARK: - Haupt-Einstiegspunkt

    static func render(
        style: BentoDesignStyle,
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        saliencyById: [String: CGPoint],
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let width = Int(canvasSize.width)
        let height = Int(canvasSize.height)
        guard width > 0, height > 0 else { return nil }

        switch style {
        case .analog35mm:
            return render35mmSingle(
                images: images,
                photos: photos,
                config: config,
                canvasSize: canvasSize,
                saliencyById: saliencyById,
                cropRectProvider: cropRectProvider
            )
        case .analog120:
            return render120MediumFormat(
                images: images,
                photos: photos,
                config: config,
                canvasSize: canvasSize,
                saliencyById: saliencyById,
                cropRectProvider: cropRectProvider
            )
        case .halfFrame:
            return renderHalfFrame(
                images: images,
                photos: photos,
                config: config,
                canvasSize: canvasSize,
                saliencyById: saliencyById,
                cropRectProvider: cropRectProvider
            )
        case .contactSheet:
            return renderContactSheet(
                images: images,
                photos: photos,
                config: config,
                canvasSize: canvasSize,
                saliencyById: saliencyById,
                cropRectProvider: cropRectProvider
            )
        default:
            return nil
        }
    }

    // MARK: - 1. 35mm Light Table & Scan

    private static func render35mmSingle(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        canvasSize: CGSize,
        saliencyById: [String: CGPoint],
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let minDim = min(canvasSize.width, canvasSize.height)
        let variant = ((config.layoutVariant % 3) + 3) % 3
        let isDarkBackdrop = variant >= 1
        let isFullFrameStrip = variant == 2
        let tableRGB = isDarkBackdrop
            ? BentoRGB(r: 0.055, g: 0.055, b: 0.060)
            : BentoRGB(r: 0.953, g: 0.941, b: 0.914) // Warmer Leuchttisch #F3F0E9
        let holeBacklightRGB = isDarkBackdrop
            ? BentoRGB(r: 0.115, g: 0.118, b: 0.128) // Subtile Leuchtplatte hinter Löchern im Dark Scan
            : tableRGB

        // 1. Leuchttisch-Hintergrund + subtile Oberflächen-Textur
        let canvasRect35 = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(tableRGB, in: colorSpace))
        ctx.fill(canvasRect35)
        if isDarkBackdrop {
            BentoTextureLibrary.drawTexture(.filmDust, in: ctx, rect: canvasRect35, blendMode: .screen, alpha: 0.16)
        } else {
            BentoTextureLibrary.drawTexture(.cottonPaper, in: ctx, rect: canvasRect35, blendMode: .multiply, alpha: 0.16)
        }

        let photo = photos.first
        let image = images.first ?? nil
        let isPortraitPhoto = (image.map { CGFloat($0.width) / max(1, CGFloat($0.height)) } ?? photo?.aspectRatio ?? 1.5) < 0.92

        let hasHeader = config.metadata.hasVisibleHeader && !isDarkBackdrop
        let captionReserve: CGFloat = hasHeader ? round(minDim * 0.105) : 0
        let outerMargin = round(minDim * (isFullFrameStrip ? 0.012 : (isDarkBackdrop ? 0.032 : 0.068)))

        let availRect = CGRect(
            x: outerMargin,
            y: outerMargin,
            width: max(60, canvasSize.width - 2 * outerMargin),
            height: max(60, canvasSize.height - 2 * outerMargin - captionReserve)
        )

        // Exakte 35mm-Proportion: Bandhöhe 35 mm, Frame 36×24 mm
        let stripRect: CGRect
        if isFullFrameStrip {
            let stripAspect: CGFloat = isPortraitPhoto ? (35.0 / 54.0) : (54.0 / 35.0)
            stripRect = fittedRect(in: availRect, aspect: stripAspect)
        } else if isPortraitPhoto {
            let stripAspect: CGFloat = 35.0 / 50.0
            stripRect = fittedRect(in: availRect, aspect: stripAspect)
        } else {
            let stripAspect: CGFloat = 50.0 / 35.0
            stripRect = fittedRect(in: availRect, aspect: stripAspect)
        }

        // Schwebender Streifen-Schatten auf der Leuchtplatte
        if !isDarkBackdrop {
            ctx.saveGState()
            let shadowColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.24])!
            ctx.setShadow(offset: CGSize(width: 0, height: round(minDim * 0.014)), blur: round(minDim * 0.026), color: shadowColor)
            ctx.setFillColor(cgColor(config.filmStock.carrierBaseRGB, in: colorSpace))
            ctx.fill(stripRect)
            ctx.restoreGState()
        }

        // Filmstreifen mit echten KS-1870 Sprocket-Holes auf eigener Ebene rendern,
        // damit danach Unified Grain + Black-Point-Match nur auf den Filmstreifen (oder nahtlos) wirken!
        let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
        let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
        let frameNumber = dynamicFrameNumber(seed: photo?.id ?? "35mm")

        if let stripCG = render35mmStripImage(
            size: stripRect.size,
            isPortrait: isPortraitPhoto,
            image: image,
            photo: photo,
            frameNumber: frameNumber,
            stock: config.filmStock,
            finish: config.filmFinish,
            showDateStamp: config.metadata.showDateStamp,
            tableRGB: holeBacklightRGB,
            saliency: saliency,
            crop: crop,
            cropRectProvider: cropRectProvider
        ) {
            ctx.saveGState()
            ctx.translateBy(x: stripRect.minX, y: stripRect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(stripCG, in: CGRect(origin: .zero, size: stripRect.size))
            ctx.restoreGState()
        }

        var headerRect: CGRect? = nil
        if hasHeader {
            let hr = CGRect(
                x: outerMargin,
                y: availRect.maxY + round(minDim * 0.022),
                width: availRect.width,
                height: max(28, captionReserve - round(minDim * 0.022))
            )
            headerRect = hr
            drawLightTableCaption(
                metadata: config.metadata,
                photo: photo,
                in: hr,
                minDim: minDim,
                colorSpace: colorSpace,
                ctx: ctx
            )
        }

        if !config.filmStock.isMonochrome && (config.filmStock == .gold200 || config.filmFinish == .analog) {
            BentoTextureLibrary.drawTexture(.lightLeak, in: ctx, rect: stripRect, blendMode: .screen, alpha: 0.18)
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: stripRect,
            headerRect: headerRect,
            slotRects: [stripRect],
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    private static func render35mmStripImage(
        size: CGSize,
        isPortrait: Bool,
        image: CGImage?,
        photo: BentoPhotoInput?,
        frameNumber: Int,
        stock: AnalogFilmStock,
        finish: AnalogFilmFinish,
        showDateStamp: Bool,
        tableRGB: BentoRGB,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> CGImage? {
        let w = max(40, Int(round(size.width)))
        let h = max(40, Int(round(size.height)))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = makeTopLeftContext(size: CGSize(width: w, height: h), colorSpace: colorSpace) else {
            return nil
        }

        let stripRect = CGRect(x: 0, y: 0, width: w, height: h)
        let refDim = isPortrait ? CGFloat(w) : CGFloat(h) // entspricht den 35 mm Filmbreite

        // Geometrie in 35-mm-Verhältnissen:
        // Gesamtbreite = 35 mm, Bildfenster-Höhe = 24 mm => Rand oben/unten je 5.5 mm (= 15.7 %)
        let bandThickness = refDim * (5.5 / 35.0)
        let frameMarginLong = (isPortrait ? CGFloat(h) : CGFloat(w)) * (7.0 / 50.0)

        let gateRect: CGRect
        let topOrLeftSprockets: [CGRect]
        let bottomOrRightSprockets: [CGRect]

        if isPortrait {
            let gateH = CGFloat(h) - 2.0 * frameMarginLong
            let gateW = CGFloat(w) - 2.0 * bandThickness
            gateRect = CGRect(x: bandThickness, y: frameMarginLong, width: gateW, height: gateH)
            // Bei Hochformat liegen Perforationen links & rechts (wir drehen die KS-1870-Lochmaße)
            let baseTop = sprocketRects35mm(
                frameSpanX: frameMarginLong,
                frameWidth: gateH,
                bandMinY: 0,
                bandHeight: bandThickness,
                isTopRow: true
            )
            let baseBot = sprocketRects35mm(
                frameSpanX: frameMarginLong,
                frameWidth: gateH,
                bandMinY: CGFloat(w) - bandThickness,
                bandHeight: bandThickness,
                isTopRow: false
            )
            topOrLeftSprockets = baseTop.map { CGRect(x: $0.minY, y: $0.minX, width: $0.height, height: $0.width) }
            bottomOrRightSprockets = baseBot.map { CGRect(x: $0.minY, y: $0.minX, width: $0.height, height: $0.width) }
        } else {
            let gateW = CGFloat(w) - 2.0 * frameMarginLong
            let gateH = CGFloat(h) - 2.0 * bandThickness
            gateRect = CGRect(x: frameMarginLong, y: bandThickness, width: gateW, height: gateH)
            topOrLeftSprockets = sprocketRects35mm(
                frameSpanX: frameMarginLong,
                frameWidth: gateW,
                bandMinY: 0,
                bandHeight: bandThickness,
                isTopRow: true
            )
            bottomOrRightSprockets = sprocketRects35mm(
                frameSpanX: frameMarginLong,
                frameWidth: gateW,
                bandMinY: CGFloat(h) - bandThickness,
                bandHeight: bandThickness,
                isTopRow: false
            )
        }

        let allSprockets = topOrLeftSprockets + bottomOrRightSprockets

        // 1. Filmträger-Dichte zeichnen (mit realistischer minimaler Dichte-Vignette)
        drawCarrierBase(in: stripRect, stock: stock, colorSpace: colorSpace, ctx: ctx)

        // 2. Halation-Überlauf + Bild im organischen Film-Gate
        drawImageWithFilmGate(
            image: image,
            seedKey: photo?.id ?? "35mm",
            slotIndex: 0,
            gateRect: gateRect,
            stock: stock,
            finish: finish,
            roughnessRatio: 0.0006,
            saliency: saliency,
            crop: crop,
            cropRectProvider: cropRectProvider,
            colorSpace: colorSpace,
            ctx: ctx
        )

        // 3. Optionaler Quartz-LED-Datumsstempel in rechter unterer Ecke (nur bei Opt-In)
        if showDateStamp, let stamp = photo?.quartzDateStampText {
            drawQuartzDateStamp(text: stamp, in: gateRect, colorSpace: colorSpace, ctx: ctx)
        }

        // 4. Optisch belichtete Randcodes (Edge Markings + DX-Barcode) sauber im Außensteg
        if !isPortrait {
            let textSize = max(6.5, bandThickness * 0.21)
            let topTextY = bandThickness * 0.11
            drawOpticalEdgeText(
                "\(stock.edgeBrandText)    ▸ \(frameNumber)   \(frameNumber)A",
                at: CGPoint(x: gateRect.minX + 6, y: topTextY),
                fontSize: textSize,
                color: stock.edgeMarkingRGB,
                colorSpace: colorSpace,
                ctx: ctx
            )
            let bottomTextY = stripRect.maxY - bandThickness * 0.34
            drawOpticalEdgeText(
                "\(frameNumber)A   ▸   \(stock.edgeBrandText)",
                at: CGPoint(x: gateRect.midX - gateRect.width * 0.28, y: bottomTextY),
                fontSize: textSize,
                color: stock.edgeMarkingRGB,
                colorSpace: colorSpace,
                ctx: ctx
            )
            drawDXBarcode(
                x: gateRect.maxX - gateRect.width * 0.20,
                y: bottomTextY + textSize * 0.12,
                width: gateRect.width * 0.18,
                height: max(3.0, textSize * 0.62),
                color: stock.edgeMarkingRGB,
                seedKey: photo?.id ?? "dx",
                colorSpace: colorSpace,
                ctx: ctx
            )
        } else {
            let textSize = max(6.5, bandThickness * 0.20)
            drawRotatedOpticalEdgeText(
                "\(stock.edgeBrandText)  ▸ \(frameNumber)  \(frameNumber)A",
                origin: CGPoint(x: bandThickness * 0.11, y: gateRect.maxY - 12),
                angle: -.pi / 2,
                fontSize: textSize,
                color: stock.edgeMarkingRGB,
                colorSpace: colorSpace,
                ctx: ctx
            )
        }

        // 5. Einheitliches Film-Finish (Korn + Black-Point) über Träger, Foto & Randbelichtung gemeinsam
        var result = ctx.makeImage()
        if let cg = result, finish != .off {
            result = applyUnifiedFilmFinish(to: cg, finish: finish, isMonochrome: stock.isMonochrome, seedKey: photo?.id ?? "35mm") ?? cg
        }

        // 6. Perforationslöcher sauber ausstanzen (mit dünner Acetat-Innenkante)
        guard let finishedStrip = result,
              let punchedCtx = makeTopLeftContext(size: CGSize(width: w, height: h), colorSpace: colorSpace) else {
            return result
        }

        // Durch die Löcher scheint die Leuchttisch-Farbe (oder Transparenz; auf Leuchtplatte direkt tableRGB + Acetat-Innenkante)
        punchedCtx.setFillColor(cgColor(tableRGB, in: colorSpace))
        punchedCtx.fill(stripRect)

        // Even-Odd-Clip: ganzer Streifen MINUS Sprocket-Holes
        let punchPath = CGMutablePath()
        punchPath.addRect(stripRect)
        for hole in allSprockets {
            let r = min(hole.width, hole.height) * 0.22
            punchPath.addRoundedRect(in: hole, cornerWidth: r, cornerHeight: r)
        }

        punchedCtx.saveGState()
        punchedCtx.addPath(punchPath)
        punchedCtx.clip(using: .evenOdd)
        punchedCtx.translateBy(x: 0, y: CGFloat(h))
        punchedCtx.scaleBy(x: 1.0, y: -1.0)
        punchedCtx.draw(finishedStrip, in: stripRect)
        punchedCtx.restoreGState()

        // Acetat-Stanzkante um jedes Loch
        for hole in allSprockets {
            let r = min(hole.width, hole.height) * 0.22
            let edgePath = CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil)
            punchedCtx.saveGState()
            punchedCtx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.02, 0.02, 0.02, 0.45])!)
            punchedCtx.setLineWidth(1.0)
            punchedCtx.addPath(edgePath)
            punchedCtx.strokePath()
            punchedCtx.restoreGState()
        }

        return punchedCtx.makeImage()
    }

    // MARK: - 2. 120 Mittelformat (KEINE Perforation, 6x7 / 6x6 Hasselblad-V-Kerben)

    private static func render120MediumFormat(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        canvasSize: CGSize,
        saliencyById: [String: CGPoint],
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let minDim = min(canvasSize.width, canvasSize.height)
        let variant = ((config.layoutVariant % 3) + 3) % 3
        let isHasselblad6x6 = (variant == 1)
        let isDarkScan = (variant == 2)

        let backdropRGB = isDarkScan
            ? BentoRGB(r: 0.055, g: 0.055, b: 0.060)
            : BentoRGB(r: 0.961, g: 0.949, b: 0.922) // Museumspapier #F5F2EB

        let canvasRect120 = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(backdropRGB, in: colorSpace))
        ctx.fill(canvasRect120)
        if isDarkScan {
            BentoTextureLibrary.drawTexture(.filmDust, in: ctx, rect: canvasRect120, blendMode: .screen, alpha: 0.16)
        } else {
            BentoTextureLibrary.drawTexture(.cottonPaper, in: ctx, rect: canvasRect120, blendMode: .multiply, alpha: 0.16)
        }

        let photo = photos.first
        let image = images.first ?? nil
        let hasHeader = config.metadata.hasVisibleHeader && !isDarkScan
        let captionReserve: CGFloat = hasHeader ? round(minDim * 0.115) : 0
        let outerMargin = round(minDim * (isDarkScan ? 0.036 : 0.078))

        let availRect = CGRect(
            x: outerMargin,
            y: outerMargin,
            width: max(60, canvasSize.width - 2 * outerMargin),
            height: max(60, canvasSize.height - 2 * outerMargin - captionReserve)
        )

        let filmAspect: CGFloat
        if isHasselblad6x6 {
            filmAspect = 60.0 / 62.0
        } else {
            let imgRatio = image.map { CGFloat($0.width) / max(1, CGFloat($0.height)) } ?? photo?.aspectRatio ?? 1.25
            filmAspect = imgRatio < 0.92 ? (60.0 / 74.0) : (74.0 / 60.0)
        }

        let stripRect = fittedRect(in: availRect, aspect: filmAspect)

        if !isDarkScan {
            ctx.saveGState()
            let shadowColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.22])!
            ctx.setShadow(offset: CGSize(width: 0, height: round(minDim * 0.012)), blur: round(minDim * 0.024), color: shadowColor)
            ctx.setFillColor(cgColor(config.filmStock.carrierBaseRGB, in: colorSpace))
            ctx.fill(stripRect)
            ctx.restoreGState()
        }

        let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
        let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

        if let filmCG = render120FrameImage(
            size: stripRect.size,
            isHasselblad6x6: isHasselblad6x6,
            image: image,
            photo: photo,
            stock: config.filmStock,
            finish: config.filmFinish,
            showDateStamp: config.metadata.showDateStamp,
            saliency: saliency,
            crop: crop,
            cropRectProvider: cropRectProvider
        ) {
            ctx.saveGState()
            ctx.translateBy(x: stripRect.minX, y: stripRect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(filmCG, in: CGRect(origin: .zero, size: stripRect.size))
            ctx.restoreGState()
        }

        var headerRect: CGRect? = nil
        if hasHeader {
            let hr = CGRect(
                x: outerMargin,
                y: availRect.maxY + round(minDim * 0.024),
                width: availRect.width,
                height: max(28, captionReserve - round(minDim * 0.024))
            )
            headerRect = hr
            drawLightTableCaption(
                metadata: config.metadata,
                photo: photo,
                in: hr,
                minDim: minDim,
                colorSpace: colorSpace,
                ctx: ctx
            )
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: stripRect,
            headerRect: headerRect,
            slotRects: [stripRect],
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    private static func render120FrameImage(
        size: CGSize,
        isHasselblad6x6: Bool,
        image: CGImage?,
        photo: BentoPhotoInput?,
        stock: AnalogFilmStock,
        finish: AnalogFilmFinish,
        showDateStamp: Bool,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> CGImage? {
        let w = max(40, Int(round(size.width)))
        let h = max(40, Int(round(size.height)))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: CGSize(width: w, height: h), colorSpace: colorSpace) else {
            return nil
        }

        let stripRect = CGRect(x: 0, y: 0, width: w, height: h)
        let minSide = CGFloat(min(w, h))
        let sidePad = round(minSide * 0.072)
        let topBottomPad = round(minSide * 0.088)
        let gateRect = CGRect(
            x: sidePad,
            y: topBottomPad,
            width: max(20, CGFloat(w) - 2 * sidePad),
            height: max(20, CGFloat(h) - 2 * topBottomPad)
        )

        // 1. Filmträger (keine Perforation!)
        drawCarrierBase(in: stripRect, stock: stock, colorSpace: colorSpace, ctx: ctx)

        // 2. Filed Negative Carrier mit optionalen Hasselblad-V-Kerben (zwei kleine Dreieckskerben links)
        drawImageWithFilmGate(
            image: image,
            seedKey: photo?.id ?? "120",
            slotIndex: 0,
            gateRect: gateRect,
            stock: stock,
            finish: finish,
            roughnessRatio: 0.0007,
            hasselbladNotches: isHasselblad6x6,
            saliency: saliency,
            crop: crop,
            cropRectProvider: cropRectProvider,
            colorSpace: colorSpace,
            ctx: ctx
        )

        if showDateStamp, let stamp = photo?.quartzDateStampText {
            drawQuartzDateStamp(text: stamp, in: gateRect, colorSpace: colorSpace, ctx: ctx)
        }

        // 3. Dezente 120-Randbelichtung oben & unten (perforationsfrei)
        let edgeFontSize = max(7.5, topBottomPad * 0.30)
        drawOpticalEdgeText(
            "\(stock.mediumFormatEdgeText)    ·    5",
            at: CGPoint(x: gateRect.minX + 4, y: topBottomPad * 0.34),
            fontSize: edgeFontSize,
            color: stock.edgeMarkingRGB,
            colorSpace: colorSpace,
            ctx: ctx
        )
        drawOpticalEdgeText(
            "6    ▸    \(isHasselblad6x6 ? "6×6" : "6×7")",
            at: CGPoint(x: gateRect.maxX - gateRect.width * 0.28, y: CGFloat(h) - topBottomPad * 0.66),
            fontSize: edgeFontSize,
            color: stock.edgeMarkingRGB,
            colorSpace: colorSpace,
            ctx: ctx
        )

        guard let base = ctx.makeImage() else { return nil }
        if finish != .off {
            return applyUnifiedFilmFinish(to: base, finish: finish, isMonochrome: stock.isMonochrome, seedKey: photo?.id ?? "120") ?? base
        }
        return base
    }

    // MARK: - 3. Half-Frame & Mehr-Bild-35mm-Filmstreifen

    private static func renderHalfFrame(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        canvasSize: CGSize,
        saliencyById: [String: CGPoint],
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 3) + 3) % 3
        let minDim = min(canvasSize.width, canvasSize.height)
        let isVerticalStrip = (variant == 2)
        let isMultiStrip = (variant == 1)

        let tableRGB = variant == 2
            ? BentoRGB(r: 0.055, g: 0.055, b: 0.060)
            : BentoRGB(r: 0.953, g: 0.941, b: 0.914)
        let holeColor = variant == 2
            ? BentoRGB(r: 0.115, g: 0.118, b: 0.128)
            : tableRGB

        let canvasRectHF = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(tableRGB, in: colorSpace))
        ctx.fill(canvasRectHF)
        if isVerticalStrip {
            BentoTextureLibrary.drawTexture(.filmDust, in: ctx, rect: canvasRectHF, blendMode: .screen, alpha: 0.16)
        } else {
            BentoTextureLibrary.drawTexture(.cottonPaper, in: ctx, rect: canvasRectHF, blendMode: .multiply, alpha: 0.16)
        }

        let hasHeader = config.metadata.hasVisibleHeader && variant != 2
        let captionReserve: CGFloat = hasHeader ? round(minDim * 0.105) : 0
        let outerMargin = round(minDim * (variant == 2 ? 0.036 : 0.064))
        let availRect = CGRect(
            x: outerMargin,
            y: outerMargin,
            width: max(60, canvasSize.width - 2 * outerMargin),
            height: max(60, canvasSize.height - 2 * outerMargin - captionReserve)
        )

        let slotCount = variant == 0 ? 2 : min(3, max(2, max(images.count, photos.count)))
        let stripAspect: CGFloat = isVerticalStrip
            ? (35.0 / CGFloat(38 * slotCount))
            : (isMultiStrip ? (CGFloat(42 * slotCount) / 35.0) : (52.0 / 35.0))
        let stripRect = fittedRect(in: availRect, aspect: stripAspect)

        if variant != 2 {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: round(minDim * 0.012)), blur: round(minDim * 0.024), color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.22])!)
            ctx.setFillColor(cgColor(config.filmStock.carrierBaseRGB, in: colorSpace))
            ctx.fill(stripRect)
            ctx.restoreGState()
        }

        drawCarrierBase(in: stripRect, stock: config.filmStock, colorSpace: colorSpace, ctx: ctx)

        let baseFrame = dynamicFrameNumber(seed: photos.first?.id ?? "hf")
        var slotRects: [CGRect] = []
        var allSprockets: [CGRect] = []

        if isVerticalStrip {
            let bandW = stripRect.width * (5.5 / 35.0)
            let gap = max(4, round(stripRect.height * 0.024))
            let endMargin = gap * 1.4
            let cellH = (stripRect.height - 2 * endMargin - CGFloat(slotCount - 1) * gap) / CGFloat(slotCount)
            let cellW = stripRect.width - 2 * bandW

            for idx in 0..<slotCount {
                let y = stripRect.minY + endMargin + CGFloat(idx) * (cellH + gap)
                let gateRect = CGRect(x: stripRect.minX + bandW, y: y, width: cellW, height: cellH)
                slotRects.append(gateRect)

                let baseTop = sprocketRects35mm(frameSpanX: y, frameWidth: cellH, bandMinY: stripRect.minX, bandHeight: bandW, isTopRow: true)
                let baseBot = sprocketRects35mm(frameSpanX: y, frameWidth: cellH, bandMinY: stripRect.maxX - bandW, bandHeight: bandW, isTopRow: false)
                allSprockets += baseTop.map { CGRect(x: $0.minY, y: $0.minX, width: $0.height, height: $0.width) }
                allSprockets += baseBot.map { CGRect(x: $0.minY, y: $0.minX, width: $0.height, height: $0.width) }

                let photo = idx < photos.count ? photos[idx] : nil
                let image = idx < images.count ? images[idx] : nil
                let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
                let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
                drawImageWithFilmGate(image: image, seedKey: photo?.id ?? "hf-\(idx)", slotIndex: idx, gateRect: gateRect, stock: config.filmStock, finish: config.filmFinish, roughnessRatio: 0.0006, saliency: saliency, crop: crop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)
                drawRotatedOpticalEdgeText("\(baseFrame + idx)A", origin: CGPoint(x: stripRect.minX + bandW * 0.14, y: gateRect.maxY - 6), angle: -.pi / 2, fontSize: max(6.5, bandW * 0.22), color: config.filmStock.edgeMarkingRGB, colorSpace: colorSpace, ctx: ctx)
            }
        } else {
            let bandH = stripRect.height * (5.5 / 35.0)
            let sideMargin = round(stripRect.width * 0.055)
            let septumGap = variant == 0 ? max(3, round(stripRect.width * 0.014)) : max(4, round(stripRect.width * 0.022))
            let totalInnerW = stripRect.width - 2 * sideMargin
            let cellW = (totalInnerW - CGFloat(slotCount - 1) * septumGap) / CGFloat(slotCount)
            let cellH = stripRect.height - 2 * bandH

            for idx in 0..<slotCount {
                let x = stripRect.minX + sideMargin + CGFloat(idx) * (cellW + septumGap)
                let gateRect = CGRect(x: x, y: stripRect.minY + bandH, width: cellW, height: cellH)
                slotRects.append(gateRect)

                let spanW = variant == 0 ? (idx == 0 ? totalInnerW : 0) : cellW
                if spanW > 0 {
                    let spanX = variant == 0 ? (stripRect.minX + sideMargin) : x
                    allSprockets += sprocketRects35mm(frameSpanX: spanX, frameWidth: spanW, bandMinY: stripRect.minY, bandHeight: bandH, isTopRow: true)
                    allSprockets += sprocketRects35mm(frameSpanX: spanX, frameWidth: spanW, bandMinY: stripRect.maxY - bandH, bandHeight: bandH, isTopRow: false)
                }

                let photo = idx < photos.count ? photos[idx] : nil
                let image = idx < images.count ? images[idx] : nil
                let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
                let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
                drawImageWithFilmGate(image: image, seedKey: photo?.id ?? "hf-\(idx)", slotIndex: idx, gateRect: gateRect, stock: config.filmStock, finish: config.filmFinish, roughnessRatio: 0.0006, saliency: saliency, crop: crop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)

                let codeText = variant == 0
                    ? (idx == 0 ? "\(config.filmStock.edgeBrandText)  ▸ \(baseFrame)" : "\(baseFrame)A  ·  HALF FRAME")
                    : "\(baseFrame + idx)A"
                drawOpticalEdgeText(codeText, at: CGPoint(x: gateRect.minX + 2, y: stripRect.maxY - bandH * 0.34), fontSize: max(6.0, bandH * 0.21), color: config.filmStock.edgeMarkingRGB, colorSpace: colorSpace, ctx: ctx)
            }
        }

        for hole in allSprockets {
            let r = min(hole.width, hole.height) * 0.22
            ctx.saveGState()
            ctx.setFillColor(cgColor(holeColor, in: colorSpace))
            ctx.addPath(CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
        }

        var headerRect: CGRect? = nil
        if hasHeader {
            let hr = CGRect(x: outerMargin, y: availRect.maxY + round(minDim * 0.022), width: availRect.width, height: max(28, captionReserve - round(minDim * 0.022)))
            headerRect = hr
            drawLightTableCaption(metadata: config.metadata, photo: photos.first, in: hr, minDim: minDim, colorSpace: colorSpace, ctx: ctx)
        }

        if !config.filmStock.isMonochrome && (config.filmStock == .gold200 || config.filmFinish == .analog) {
            BentoTextureLibrary.drawTexture(.lightLeak, in: ctx, rect: stripRect, blendMode: .screen, alpha: 0.18)
        }

        guard var out = ctx.makeImage() else { return nil }
        if config.filmFinish != .off {
            out = applyUnifiedFilmFinish(to: out, finish: config.filmFinish, isMonochrome: config.filmStock.isMonochrome, seedKey: photos.first?.id ?? "hf") ?? out
        }

        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: stripRect,
            headerRect: headerRect,
            slotRects: slotRects,
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - 4. 35mm Kontaktbogen (Dunkel Rot / Dunkel Gelb / Leuchttisch / Clean Proof)

    private static func renderContactSheet(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        canvasSize: CGSize,
        saliencyById: [String: CGPoint],
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let count = max(2, min(BentoCollageLimits.maxPhotos, max(images.count, photos.count)))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let minDim = min(canvasSize.width, canvasSize.height)
        let variant = ((config.layoutVariant % 4) + 4) % 4
        let isLightTable = (variant == 2)
        let isCleanProof = (variant == 3)
        let greaseRGB = variant == 1
            ? BentoRGB(r: 0.902, g: 0.722, b: 0.227) // Labor-Wachsstift Gelb #E6B83A
            : BentoRGB(r: 0.855, g: 0.263, b: 0.188) // Labor-Wachsstift Rot #D94330

        let canvasRectSheet = CGRect(origin: .zero, size: canvasSize)
        let sheetBg = isLightTable
            ? BentoRGB(r: 0.953, g: 0.941, b: 0.914) // Warmes Leuchttisch-Licht #F3F0E9
            : BentoRGB(r: 0.055, g: 0.055, b: 0.059) // Labor-Schwarz (#0E0E0F)
        ctx.setFillColor(cgColor(sheetBg, in: colorSpace))
        ctx.fill(canvasRectSheet)
        if isLightTable {
            BentoTextureLibrary.drawTexture(.cottonPaper, in: ctx, rect: canvasRectSheet, blendMode: .multiply, alpha: 0.16)
        } else {
            BentoTextureLibrary.drawTexture(.filmDust, in: ctx, rect: canvasRectSheet, blendMode: .screen, alpha: 0.16)
        }

        let outerPad = round(minDim * 0.044)
        let innerW = canvasSize.width - 2 * outerPad

        let hasHeader = config.metadata.hasVisibleHeader || isCleanProof
        let headerH: CGFloat = hasHeader ? round(minDim * 0.092) : 0
        let headerRect: CGRect? = hasHeader ? CGRect(x: outerPad, y: outerPad, width: innerW, height: headerH) : nil

        if let hr = headerRect {
            drawContactSheetHeader(
                metadata: config.metadata,
                stock: config.filmStock,
                isLightBackdrop: isLightTable,
                defaultTitle: isCleanProof ? "PROOF · 35MM" : "CONTACT SHEET",
                in: hr,
                minDim: minDim,
                colorSpace: colorSpace,
                ctx: ctx
            )
        }

        let topOffset = hasHeader ? (outerPad + headerH + round(minDim * 0.02)) : outerPad
        let gridAvail = CGRect(
            x: outerPad,
            y: topOffset,
            width: innerW,
            height: max(60, canvasSize.height - topOffset - outerPad)
        )

        let gridAspect = gridAvail.width / max(1, gridAvail.height)
        let columns: Int
        if count <= 4 {
            columns = 2
        } else if gridAspect < 0.72 && count <= 6 {
            // Im 9:16-Hochformat lieber 3×2 größere Frames statt 2×3 schmale Streifen
            columns = 2
        } else {
            columns = 3
        }
        let rows = Int(ceil(Double(count) / Double(columns)))
        let rowGap = round(minDim * 0.024)
        let colGap = round(minDim * 0.012)

        let maxStripH = (gridAvail.height - CGFloat(max(0, rows - 1)) * rowGap) / CGFloat(max(1, rows))
        // Ein 35mm-Streifen mit `columns` 3:2-Frames hat Höhe = cellW * (35 / (36 + gap))
        let cellW = (gridAvail.width - CGFloat(columns + 1) * colGap) / CGFloat(columns)
        let idealStripH = cellW * (35.0 / 36.0) * 1.12
        let stripH = min(maxStripH, idealStripH)
        let totalHeight = CGFloat(rows) * stripH + CGFloat(max(0, rows - 1)) * rowGap
        let startY = gridAvail.minY + max(0, (gridAvail.height - totalHeight) / 2.0)

        var slotRects: [CGRect] = []
        var heroRect: CGRect?

        for row in 0..<rows {
            let stripRect = CGRect(
                x: gridAvail.minX,
                y: startY + CGFloat(row) * (stripH + rowGap),
                width: gridAvail.width,
                height: stripH
            )
            // Filmstreifen-Basis zeichnen
            drawCarrierBase(in: stripRect, stock: config.filmStock, colorSpace: colorSpace, ctx: ctx)

            let bandH = stripRect.height * (5.5 / 35.0)
            let frameH = stripRect.height - 2 * bandH
            let rowStartIdx = row * columns
            let rowEndIdx = min(count, rowStartIdx + columns)

            for idx in rowStartIdx..<rowEndIdx {
                let col = idx - rowStartIdx
                let frameX = stripRect.minX + colGap + CGFloat(col) * (cellW + colGap)
                let gateRect = CGRect(x: frameX, y: stripRect.minY + bandH, width: cellW, height: frameH)
                slotRects.append(gateRect)
                if idx == 0 {
                    heroRect = gateRect
                }

                // Perforationslöcher oben & unten pro Frame (8 Löcher)
                let topHoles = sprocketRects35mm(frameSpanX: gateRect.minX, frameWidth: gateRect.width, bandMinY: stripRect.minY, bandHeight: bandH, isTopRow: true)
                let botHoles = sprocketRects35mm(frameSpanX: gateRect.minX, frameWidth: gateRect.width, bandMinY: stripRect.maxY - bandH, bandHeight: bandH, isTopRow: false)
                let holeColor = isLightTable ? sheetBg : BentoRGB(r: 0.105, g: 0.105, b: 0.112)
                for hole in topHoles + botHoles {
                    let r = min(hole.width, hole.height) * 0.22
                    let path = CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil)
                    ctx.saveGState()
                    ctx.setFillColor(cgColor(holeColor, in: colorSpace))
                    ctx.addPath(path)
                    ctx.fillPath()
                    ctx.restoreGState()
                }

                let photo = idx < photos.count ? photos[idx] : nil
                let image = idx < images.count ? images[idx] : nil
                let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
                let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

                drawImageWithFilmGate(
                    image: image,
                    seedKey: photo?.id ?? "cs-\(idx)",
                    slotIndex: idx,
                    gateRect: gateRect,
                    stock: config.filmStock,
                    finish: config.filmFinish,
                    roughnessRatio: 0.0006,
                    saliency: saliency,
                    crop: crop,
                    cropRectProvider: cropRectProvider,
                    colorSpace: colorSpace,
                    ctx: ctx
                )

                // Frame-Nummer im unteren Außensteg (`01A` .. `09A`), sauber unter den Löchern
                let fontSize = max(6.0, bandH * 0.22)
                let label = String(format: "%02dA", idx + 1)
                drawOpticalEdgeText(
                    label,
                    at: CGPoint(x: gateRect.minX + 4, y: stripRect.maxY - bandH * 0.34),
                    fontSize: fontSize,
                    color: config.filmStock.edgeMarkingRGB,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            }
        }

        // Wachsstift-Kringel ums Hero (Slot 0) bzw. feine Crop-Marks bei Clean Proof
        if let heroRect {
            if isCleanProof {
                let tick = max(6, round(heroRect.width * 0.06))
                let mark = heroRect.insetBy(dx: -4, dy: -4)
                ctx.saveGState()
                ctx.setStrokeColor(cgColor(config.filmStock.edgeMarkingRGB, in: colorSpace))
                ctx.setLineWidth(max(1.5, minDim * 0.0022))
                ctx.beginPath()
                ctx.move(to: CGPoint(x: mark.minX, y: mark.minY + tick))
                ctx.addLine(to: CGPoint(x: mark.minX, y: mark.minY))
                ctx.addLine(to: CGPoint(x: mark.minX + tick, y: mark.minY))
                ctx.move(to: CGPoint(x: mark.maxX - tick, y: mark.minY))
                ctx.addLine(to: CGPoint(x: mark.maxX, y: mark.minY))
                ctx.addLine(to: CGPoint(x: mark.maxX, y: mark.minY + tick))
                ctx.move(to: CGPoint(x: mark.minX, y: mark.maxY - tick))
                ctx.addLine(to: CGPoint(x: mark.minX, y: mark.maxY))
                ctx.addLine(to: CGPoint(x: mark.minX + tick, y: mark.maxY))
                ctx.move(to: CGPoint(x: mark.maxX - tick, y: mark.maxY))
                ctx.addLine(to: CGPoint(x: mark.maxX, y: mark.maxY))
                ctx.addLine(to: CGPoint(x: mark.maxX, y: mark.maxY - tick))
                ctx.strokePath()
                ctx.restoreGState()
            } else {
                drawGreasePencilCircle(
                    around: heroRect,
                    color: greaseRGB,
                    seedKey: photos.first?.id ?? "hero",
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            }
        }

        guard var out = ctx.makeImage() else { return nil }
        if config.filmFinish != .off {
            out = applyUnifiedFilmFinish(
                to: out,
                finish: config.filmFinish,
                isMonochrome: config.filmStock.isMonochrome,
                seedKey: photos.first?.id ?? "contact"
            ) ?? out
        }

        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: gridAvail,
            headerRect: headerRect,
            slotRects: slotRects,
            variantCount: 4,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - Film-Bausteine (Gate, Halation, Edge-Codes, Quartz-LED, Wachsstift, Korn)

    private static func drawCarrierBase(
        in rect: CGRect,
        stock: AnalogFilmStock,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(cgColor(stock.carrierBaseRGB, in: colorSpace))
        ctx.fill(rect)

        // Subtile Scanner-Dichtevariation (leichter Randabfall)
        let base = stock.carrierBaseRGB
        let darker = BentoRGB(r: max(0.03, base.r - 0.014), g: max(0.03, base.g - 0.014), b: max(0.03, base.b - 0.014), a: 0.45)
        let lighter = BentoRGB(r: base.r + 0.012, g: base.g + 0.012, b: base.b + 0.012, a: 0.25)
        if let grad = CGGradient(
            colorsSpace: colorSpace,
            colors: [cgColor(darker, in: colorSpace), cgColor(lighter, in: colorSpace), cgColor(darker, in: colorSpace)] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.minX, y: rect.minY),
                end: CGPoint(x: rect.maxX, y: rect.maxY),
                options: []
            )
        }
        ctx.restoreGState()
    }

    private static func drawImageWithFilmGate(
        image: CGImage?,
        seedKey: String,
        slotIndex: Int,
        gateRect: CGRect,
        stock: AnalogFilmStock,
        finish: AnalogFilmFinish,
        roughnessRatio: CGFloat,
        hasselbladNotches: Bool = false,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let gatePath = organicGatePath(
            rect: gateRect,
            seedKey: seedKey,
            slotIndex: slotIndex,
            roughnessRatio: roughnessRatio,
            hasselbladNotches: hasselbladNotches
        )

        // A. Halation-Überlauf hinter dem Bildfenster (warmer Glow heller Bildränder in den Filmrand)
        if let image, stock.halationStrength > 0.05 {
            drawHalationUnderlay(
                image: image,
                gateRect: gateRect,
                stock: stock,
                saliency: saliency,
                crop: crop,
                cropRectProvider: cropRectProvider,
                ctx: ctx
            )
        }

        // B. Bild im organischen Gate
        ctx.saveGState()
        ctx.addPath(gatePath)
        ctx.clip()

        if let image {
            let prepared = prepareImageForFilm(image: image, stock: stock, finish: finish)
            let srcSize = CGSize(width: prepared.width, height: prepared.height)
            let cropRect = cropRectProvider(srcSize, gateRect.size, saliency, crop)
            let cropped = prepared.cropping(to: cropRect) ?? prepared

            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.translateBy(x: gateRect.minX, y: gateRect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(cropped, in: CGRect(origin: .zero, size: gateRect.size))
            ctx.restoreGState()
        } else {
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.14, 0.14, 0.15, 1.0])!)
            ctx.fill(gateRect)
        }
        ctx.restoreGState()

        // C. Optical Feathering (0.8–1.4 px weiche Filmfenster-Kante statt harter 1px-Vektorkante)
        ctx.saveGState()
        ctx.setStrokeColor(cgColor(BentoRGB(
            r: stock.carrierBaseRGB.r,
            g: stock.carrierBaseRGB.g,
            b: stock.carrierBaseRGB.b,
            a: 0.72
        ), in: colorSpace))
        ctx.setLineWidth(max(1.2, min(gateRect.width, gateRect.height) * 0.0032))
        ctx.addPath(gatePath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func organicGatePath(
        rect: CGRect,
        seedKey: String,
        slotIndex: Int,
        roughnessRatio: CGFloat,
        hasselbladNotches: Bool
    ) -> CGPath {
        var rng = SplitMix64(string: seedKey, salt: slotIndex + 71)
        let minSide = min(rect.width, rect.height)
        let cornerR = max(1.5, minSide * 0.008)
        let amp = minSide * roughnessRatio

        let p = CGMutablePath()
        let steps = 14

        // Oben links nach Ecke
        p.move(to: CGPoint(x: rect.minX + cornerR, y: rect.minY))
        for i in 1..<steps {
            let t = CGFloat(i) / CGFloat(steps)
            let x = rect.minX + cornerR + t * (rect.width - 2 * cornerR)
            let y = rect.minY + CGFloat(rng.nextSigned()) * amp
            p.addLine(to: CGPoint(x: x, y: y))
        }
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + cornerR),
            control: CGPoint(x: rect.maxX, y: rect.minY)
        )

        // Rechts runter
        for i in 1..<steps {
            let t = CGFloat(i) / CGFloat(steps)
            let x = rect.maxX + CGFloat(rng.nextSigned()) * amp
            let y = rect.minY + cornerR + t * (rect.height - 2 * cornerR)
            p.addLine(to: CGPoint(x: x, y: y))
        }
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - cornerR, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )

        // Unten nach links
        for i in 1..<steps {
            let t = CGFloat(i) / CGFloat(steps)
            let x = rect.maxX - cornerR - t * (rect.width - 2 * cornerR)
            let y = rect.maxY + CGFloat(rng.nextSigned()) * amp
            p.addLine(to: CGPoint(x: x, y: y))
        }
        p.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - cornerR),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )

        // Links hoch (optional mit den 2 typischen Hasselblad-V-Kerben)
        let notchDepth = minSide * 0.015
        let notchHalfH = minSide * 0.014
        let notch1Y = rect.minY + rect.height * 0.36
        let notch2Y = rect.minY + rect.height * 0.64

        if hasselbladNotches {
            p.addLine(to: CGPoint(x: rect.minX, y: notch2Y + notchHalfH))
            p.addLine(to: CGPoint(x: rect.minX - notchDepth, y: notch2Y))
            p.addLine(to: CGPoint(x: rect.minX, y: notch2Y - notchHalfH))
            p.addLine(to: CGPoint(x: rect.minX, y: notch1Y + notchHalfH))
            p.addLine(to: CGPoint(x: rect.minX - notchDepth, y: notch1Y))
            p.addLine(to: CGPoint(x: rect.minX, y: notch1Y - notchHalfH))
        } else {
            for i in 1..<steps {
                let t = CGFloat(i) / CGFloat(steps)
                let x = rect.minX + CGFloat(rng.nextSigned()) * amp
                let y = rect.maxY - cornerR - t * (rect.height - 2 * cornerR)
                p.addLine(to: CGPoint(x: x, y: y))
            }
        }

        p.addQuadCurve(
            to: CGPoint(x: rect.minX + cornerR, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY)
        )
        p.closeSubpath()
        return p
    }

    private static func drawHalationUnderlay(
        image: CGImage,
        gateRect: CGRect,
        stock: AnalogFilmStock,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect,
        ctx: CGContext
    ) {
        let srcSize = CGSize(width: image.width, height: image.height)
        let cropRect = cropRectProvider(srcSize, gateRect.size, saliency, crop)
        guard let cropped = image.cropping(to: cropRect) else { return }

        // Kompakt in CoreImage weichzeichnen und mit Halation-Farbe einfärben
        let ciInput = CIImage(cgImage: cropped)
        let blurRadius = max(3.0, min(gateRect.width, gateRect.height) * 0.018)

        guard let threshold = CIFilter(name: "CIColorMatrix", parameters: [
            kCIInputImageKey: ciInput,
            "inputRVector": CIVector(x: 1.4, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1.1, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.7, w: 0),
            "inputAVector": CIVector(x: 0.35, y: 0.45, z: 0.2, w: 0),
            "inputBiasVector": CIVector(x: -0.55, y: -0.55, z: -0.55, w: -0.52)
        ])?.outputImage else { return }

        let hal = stock.halationRGB
        guard let tinted = CIFilter(name: "CIColorMatrix", parameters: [
            kCIInputImageKey: threshold,
            "inputRVector": CIVector(x: hal.r, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: hal.g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: hal.b, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: stock.halationStrength)
        ])?.outputImage else { return }

        let blurred = tinted.clampedToExtent().applyingGaussianBlur(sigma: blurRadius).cropped(to: ciInput.extent.insetBy(dx: -blurRadius * 2, dy: -blurRadius * 2))
        guard let halCG = sharedCIContext.createCGImage(blurred, from: blurred.extent) else { return }

        let expand = min(gateRect.width, gateRect.height) * 0.022
        let target = gateRect.insetBy(dx: -expand, dy: -expand)

        ctx.saveGState()
        ctx.setBlendMode(.screen)
        ctx.translateBy(x: target.minX, y: target.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.draw(halCG, in: CGRect(origin: .zero, size: target.size))
        ctx.restoreGState()
    }

    private static func dynamicFrameNumber(seed: String) -> Int {
        var rng = SplitMix64(string: seed, salt: 42)
        return 8 + Int(rng.nextUInt64() % 26)
    }

    private static func prepareImageForFilm(
        image: CGImage,
        stock: AnalogFilmStock,
        finish: AnalogFilmFinish
    ) -> CGImage {
        var ci = CIImage(cgImage: image)

        switch stock {
        case .triX400:
            if let mono = CIFilter(name: "CIColorControls", parameters: [
                kCIInputImageKey: ci,
                kCIInputSaturationKey: 0.0,
                kCIInputContrastKey: 1.12
            ])?.outputImage {
                ci = mono
            }
        case .portra400:
            if let graded = CIFilter(name: "CIColorMatrix", parameters: [
                kCIInputImageKey: ci,
                "inputRVector": CIVector(x: 1.03, y: 0.01, z: 0.0, w: 0),
                "inputGVector": CIVector(x: 0.0, y: 1.01, z: 0.0, w: 0),
                "inputBVector": CIVector(x: 0.0, y: 0.0, z: 0.96, w: 0),
                "inputBiasVector": CIVector(x: 0.008, y: 0.005, z: 0.0, w: 0)
            ])?.outputImage {
                ci = graded
            }
            if let ctrl = CIFilter(name: "CIColorControls", parameters: [
                kCIInputImageKey: ci,
                kCIInputSaturationKey: 0.96,
                kCIInputContrastKey: 1.03
            ])?.outputImage {
                ci = ctrl
            }
        case .gold200:
            if let graded = CIFilter(name: "CIColorMatrix", parameters: [
                kCIInputImageKey: ci,
                "inputRVector": CIVector(x: 1.06, y: 0.02, z: 0.0, w: 0),
                "inputGVector": CIVector(x: 0.0, y: 1.02, z: 0.0, w: 0),
                "inputBVector": CIVector(x: 0.0, y: 0.0, z: 0.92, w: 0),
                "inputBiasVector": CIVector(x: 0.014, y: 0.006, z: -0.004, w: 0)
            ])?.outputImage {
                ci = graded
            }
            if let ctrl = CIFilter(name: "CIColorControls", parameters: [
                kCIInputImageKey: ci,
                kCIInputSaturationKey: 1.09,
                kCIInputContrastKey: 1.06
            ])?.outputImage {
                ci = ctrl
            }
        case .cinestill800:
            if let graded = CIFilter(name: "CIColorMatrix", parameters: [
                kCIInputImageKey: ci,
                "inputRVector": CIVector(x: 1.01, y: 0.0, z: 0.01, w: 0),
                "inputGVector": CIVector(x: 0.0, y: 1.00, z: 0.02, w: 0),
                "inputBVector": CIVector(x: 0.0, y: 0.02, z: 1.04, w: 0),
                "inputBiasVector": CIVector(x: -0.005, y: 0.002, z: 0.012, w: 0)
            ])?.outputImage {
                ci = graded
            }
            if let ctrl = CIFilter(name: "CIColorControls", parameters: [
                kCIInputImageKey: ci,
                kCIInputSaturationKey: 1.02,
                kCIInputContrastKey: 1.07
            ])?.outputImage {
                ci = ctrl
            }
        }

        if finish.blackLift > 0.001 {
            let lift = finish.blackLift
            let scale = 1.0 - lift * 0.6
            if let matrix = CIFilter(name: "CIColorMatrix", parameters: [
                kCIInputImageKey: ci,
                "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
                "inputBiasVector": CIVector(x: lift, y: lift * 0.96, z: lift * 0.92, w: 0)
            ])?.outputImage {
                ci = matrix
            }
        }

        return sharedCIContext.createCGImage(ci, from: ci.extent) ?? image
    }

    private static func applyUnifiedFilmFinish(
        to image: CGImage,
        finish: AnalogFilmFinish,
        isMonochrome: Bool,
        seedKey: String
    ) -> CGImage? {
        let strength = finish.grainAmount
        guard strength > 0.001 else { return image }

        let base = CIImage(cgImage: image)
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return image }

        var rng = SplitMix64(string: seedKey, salt: 903)
        let offsetX = CGFloat(Int(rng.nextUnit() * 1000))
        let offsetY = CGFloat(Int(rng.nextUnit() * 1000))
        let shiftedNoise = noise.transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY)).cropped(to: base.extent)

        // Subtil leicht weicheres Korn (realistische Emulsionscluster statt harter 1px-Digital-Pixel)
        let grainSoft = shiftedNoise.applyingGaussianBlur(sigma: 0.45).cropped(to: base.extent)
        let centeredGrain: CIImage
        if isMonochrome {
            centeredGrain = grainSoft.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
        } else {
            centeredGrain = grainSoft.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.35])
        }

        // Korn auf ±strength um 0.5 legen und per Soft-Light/Overlay sanft mit dem ganzen Streifen verschmelzen
        guard let scaledGrain = CIFilter(name: "CIColorMatrix", parameters: [
            kCIInputImageKey: centeredGrain,
            "inputRVector": CIVector(x: strength, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: strength, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: strength, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.32),
            "inputBiasVector": CIVector(x: 0.5 - strength * 0.5, y: 0.5 - strength * 0.5, z: 0.5 - strength * 0.5, w: 0)
        ])?.outputImage else { return image }

        guard let blended = CIFilter(name: "CISoftLightBlendMode", parameters: [
            kCIInputImageKey: scaledGrain,
            kCIInputBackgroundImageKey: base
        ])?.outputImage else { return image }

        return sharedCIContext.createCGImage(blended.cropped(to: base.extent), from: base.extent)
    }

    // MARK: - Optisch belichtete Edge Codes & DX Barcode

    private static func drawOpticalEdgeText(
        _ text: String,
        at origin: CGPoint,
        fontSize: CGFloat,
        color: BentoRGB,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let font = CTFontCreateWithName("DINCondensed-Bold" as CFString, fontSize, nil)
        let glowColor = CGColor(colorSpace: colorSpace, components: [color.r, color.g, color.b, 0.52])!
        let coreColor = CGColor(colorSpace: colorSpace, components: [color.r, color.g, color.b, 0.86])!

        // Pass 1: Weicher Emulsions-Bloom
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: max(1.6, fontSize * 0.35), color: glowColor)
        let glowAttr = CFAttributedStringCreate(nil, text as CFString, [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: glowColor
        ] as CFDictionary)!
        let glowLine = CTLineCreateWithAttributedString(glowAttr)
        drawTextLine(glowLine, at: CGPoint(x: origin.x, y: origin.y + CTFontGetAscent(font)), in: ctx)
        ctx.restoreGState()

        // Pass 2: Kern der Randbelichtung
        ctx.saveGState()
        let coreAttr = CFAttributedStringCreate(nil, text as CFString, [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: coreColor
        ] as CFDictionary)!
        let coreLine = CTLineCreateWithAttributedString(coreAttr)
        drawTextLine(coreLine, at: CGPoint(x: origin.x, y: origin.y + CTFontGetAscent(font)), in: ctx)
        ctx.restoreGState()
    }

    private static func drawRotatedOpticalEdgeText(
        _ text: String,
        origin: CGPoint,
        angle: CGFloat,
        fontSize: CGFloat,
        color: BentoRGB,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.rotate(by: angle)
        drawOpticalEdgeText(text, at: .zero, fontSize: fontSize, color: color, colorSpace: colorSpace, ctx: ctx)
        ctx.restoreGState()
    }

    private static func drawDXBarcode(
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat,
        color: BentoRGB,
        seedKey: String,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        var rng = SplitMix64(string: seedKey, salt: 19)
        let bars = 18
        let unit = width / CGFloat(bars * 2)
        let barColor = CGColor(colorSpace: colorSpace, components: [color.r, color.g, color.b, 0.72])!
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 1.5, color: CGColor(colorSpace: colorSpace, components: [color.r, color.g, color.b, 0.4])!)
        ctx.setFillColor(barColor)
        var cursorX = x
        for i in 0..<bars {
            let bw = (i.isMultiple(of: 3) || rng.nextUnit() > 0.55) ? unit * 1.6 : unit * 0.85
            ctx.fill(CGRect(x: cursorX, y: y, width: bw, height: height))
            cursorX += bw + unit * (0.7 + CGFloat(rng.nextUnit()) * 0.8)
            if cursorX > x + width { break }
        }
        ctx.restoreGState()
    }

    // MARK: - 7-Segment Quartz LED Datumsstempel

    private static func drawQuartzDateStamp(
        text: String,
        in gateRect: CGRect,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let digitH = max(9.0, min(gateRect.width, gateRect.height) * 0.036)
        let digitW = digitH * 0.55
        let spacing = digitH * 0.24
        let segThick = max(1.2, digitH * 0.14)

        var totalW: CGFloat = 0
        for ch in text {
            totalW += (ch == " " || ch == "'") ? digitW * 0.5 : (digitW + spacing)
        }

        let startX = gateRect.maxX - totalW - gateRect.width * 0.042
        let startY = gateRect.maxY - digitH - gateRect.height * 0.042

        let ledCore = CGColor(colorSpace: colorSpace, components: [0.95, 0.31, 0.11, 0.92])!
        let ledHalo = CGColor(colorSpace: colorSpace, components: [0.96, 0.24, 0.06, 0.75])!

        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: max(3.0, digitH * 0.45), color: ledHalo)
        ctx.setStrokeColor(ledCore)
        ctx.setFillColor(ledCore)
        ctx.setLineWidth(segThick)
        ctx.setLineCap(.round)

        var cursorX = startX
        for ch in text {
            if ch == " " {
                cursorX += digitW * 0.55
                continue
            }
            if ch == "'" {
                ctx.fill(CGRect(x: cursorX + digitW * 0.1, y: startY, width: segThick, height: digitH * 0.30))
                cursorX += digitW * 0.48
                continue
            }
            if let mask = sevenSegmentMask(for: ch) {
                drawSevenSegmentDigit(
                    mask: mask,
                    rect: CGRect(x: cursorX, y: startY, width: digitW, height: digitH),
                    in: ctx
                )
            }
            cursorX += digitW + spacing
        }
        ctx.restoreGState()
    }

    private static func sevenSegmentMask(for ch: Character) -> UInt8? {
        // Bits: 0=top, 1=topRight, 2=bottomRight, 3=bottom, 4=bottomLeft, 5=topLeft, 6=middle
        switch ch {
        case "0": return 0b0111111
        case "1": return 0b0000110
        case "2": return 0b1011011
        case "3": return 0b1001111
        case "4": return 0b1100110
        case "5": return 0b1101101
        case "6": return 0b1111101
        case "7": return 0b0000111
        case "8": return 0b1111111
        case "9": return 0b1101111
        default: return nil
        }
    }

    private static func drawSevenSegmentDigit(mask: UInt8, rect: CGRect, in ctx: CGContext) {
        let midY = rect.midY
        let pad = rect.width * 0.08
        let l = rect.minX + pad
        let r = rect.maxX - pad
        let t = rect.minY + pad
        let b = rect.maxY - pad

        let segments: [(bit: UInt8, CGPoint, CGPoint)] = [
            (0, CGPoint(x: l, y: t), CGPoint(x: r, y: t)),
            (1, CGPoint(x: r, y: t), CGPoint(x: r, y: midY)),
            (2, CGPoint(x: r, y: midY), CGPoint(x: r, y: b)),
            (3, CGPoint(x: l, y: b), CGPoint(x: r, y: b)),
            (4, CGPoint(x: l, y: midY), CGPoint(x: l, y: b)),
            (5, CGPoint(x: l, y: t), CGPoint(x: l, y: midY)),
            (6, CGPoint(x: l, y: midY), CGPoint(x: r, y: midY))
        ]
        for seg in segments where (mask & (1 << seg.bit)) != 0 {
            ctx.beginPath()
            ctx.move(to: seg.1)
            ctx.addLine(to: seg.2)
            ctx.strokePath()
        }
    }

    // MARK: - Organischer Wachsstift-Kringel (Grease Pencil)

    private static func drawGreasePencilCircle(
        around rect: CGRect,
        color: BentoRGB,
        seedKey: String,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        var rng = SplitMix64(string: seedKey, salt: 505)
        let padX = rect.width * 0.065
        let padY = rect.height * 0.08
        let oval = rect.insetBy(dx: -padX, dy: -padY)
        let cx = oval.midX
        let cy = oval.midY
        let rx = oval.width * 0.5
        let ry = oval.height * 0.5
        let baseWidth = max(2.2, min(rect.width, rect.height) * 0.022)

        // Zwei leicht versetzte handgezeichnete Überlapp-Schleifen mit weichen Spline-Kurven
        for pass in 0..<2 {
            let pointsCount = 64
            let startAngle = -0.35 + Double(pass) * 0.24
            let endAngle = startAngle + Double.pi * (pass == 0 ? 2.16 : 1.62)

            var pts: [CGPoint] = []
            for i in 0...pointsCount {
                let frac = Double(i) / Double(pointsCount)
                let angle = startAngle + frac * (endAngle - startAngle)
                // Glatte niederfrequente Hand-Abweichung statt hochfrequentem Zickzack
                let smoothDrift = 1.0 + 0.032 * sin(angle * 3.0 + Double(pass)) + 0.018 * cos(angle * 5.0) + rng.nextSigned() * 0.007
                let px = cx + CGFloat(cos(angle) * Double(rx) * smoothDrift)
                let py = cy + CGFloat(sin(angle) * Double(ry) * smoothDrift)
                pts.append(CGPoint(x: px, y: py))
            }

            for i in 0..<(pts.count - 2) {
                let p0 = pts[i]
                let p1 = pts[i + 1]
                let p2 = pts[i + 2]
                let mid1 = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
                let mid2 = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
                let alpha = (pass == 0 ? 0.84 : 0.42) + rng.nextSigned() * 0.08
                let strokeW = baseWidth * CGFloat(0.82 + rng.nextUnit() * 0.36)

                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 1.0, color: CGColor(colorSpace: colorSpace, components: [color.r, color.g, color.b, 0.3])!)
                ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [color.r, color.g, color.b, max(0.25, min(0.95, alpha))])!)
                ctx.setLineWidth(strokeW)
                ctx.setLineCap(.round)
                ctx.beginPath()
                ctx.move(to: mid1)
                ctx.addQuadCurve(to: mid2, control: p1)
                ctx.strokePath()
                ctx.restoreGState()
            }
        }
    }

    // MARK: - Leuchttisch- & Kontaktbogen-Typografie

    private static func drawLightTableCaption(
        metadata: BentoCollageMetadata,
        photo: BentoPhotoInput?,
        in rect: CGRect,
        minDim: CGFloat,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let title = metadata.effectiveTitle
        let meta = metadata.effectiveMetaLine
        let exif = metadata.showExif ? (photo?.formattedCameraLine ?? "") : ""

        let titleColor = CGColor(colorSpace: colorSpace, components: [0.12, 0.11, 0.10, 1.0])!
        let metaColor = CGColor(colorSpace: colorSpace, components: [0.43, 0.41, 0.38, 1.0])!

        var y = rect.minY
        if !title.isEmpty {
            let fontSize = max(14, round(minDim * 0.028))
            let font = CTFontCreateWithName("Georgia-Bold" as CFString, fontSize, nil)
            let line = makeLine(text: title, font: font, color: titleColor)
            drawTextLine(line, at: CGPoint(x: rect.minX, y: y + CTFontGetAscent(font)), in: ctx)
            y += fontSize * 1.25
        }

        let bottomLine = [meta, exif].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        if !bottomLine.isEmpty {
            let fontSize = max(9.5, round(minDim * 0.0145))
            let font = CTFontCreateWithName("Menlo-Regular" as CFString, fontSize, nil)
            let line = makeLine(text: bottomLine, font: font, color: metaColor)
            drawTextLine(line, at: CGPoint(x: rect.minX, y: y + CTFontGetAscent(font)), in: ctx)
        }
    }

    private static func drawContactSheetHeader(
        metadata: BentoCollageMetadata,
        stock: AnalogFilmStock,
        isLightBackdrop: Bool = false,
        defaultTitle: String = "CONTACT SHEET",
        in rect: CGRect,
        minDim: CGFloat,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let title = metadata.effectiveTitle.isEmpty ? defaultTitle : metadata.effectiveTitle.uppercased()
        let metaParts = [metadata.effectiveMetaLine, stock.edgeBrandText].filter { !$0.isEmpty }
        let meta = metaParts.joined(separator: "  ·  ").uppercased()

        let titleColor = isLightBackdrop
            ? CGColor(colorSpace: colorSpace, components: [0.12, 0.11, 0.10, 1.0])!
            : CGColor(colorSpace: colorSpace, components: [0.92, 0.90, 0.86, 1.0])!
        let metaColor = isLightBackdrop
            ? CGColor(colorSpace: colorSpace, components: [0.42, 0.36, 0.30, 0.95])!
            : CGColor(colorSpace: colorSpace, components: [stock.edgeMarkingRGB.r, stock.edgeMarkingRGB.g, stock.edgeMarkingRGB.b, 0.9])!

        let titleSize = max(13, round(minDim * 0.026))
        let titleFont = CTFontCreateWithName("Menlo-Bold" as CFString, titleSize, nil)
        let titleLine = makeLine(text: title, font: titleFont, color: titleColor)
        drawTextLine(titleLine, at: CGPoint(x: rect.minX, y: rect.minY + CTFontGetAscent(titleFont)), in: ctx)

        if !meta.isEmpty {
            let metaSize = max(9, round(minDim * 0.014))
            let metaFont = CTFontCreateWithName("Menlo-Regular" as CFString, metaSize, nil)
            let metaLine = makeLine(text: meta, font: metaFont, color: metaColor)
            drawTextLine(metaLine, at: CGPoint(x: rect.minX, y: rect.minY + titleSize * 1.32 + CTFontGetAscent(metaFont)), in: ctx)
        }
    }

    // MARK: - CoreGraphics Helfer

    private static func fittedRect(in container: CGRect, aspect: CGFloat) -> CGRect {
        let containerAspect = container.width / max(1, container.height)
        if containerAspect > aspect {
            let h = container.height
            let w = h * aspect
            return CGRect(x: container.minX + (container.width - w) / 2.0, y: container.minY, width: w, height: h)
        } else {
            let w = container.width
            let h = w / aspect
            return CGRect(x: container.minX, y: container.minY + (container.height - h) / 2.0, width: w, height: h)
        }
    }

    private static func makeTopLeftContext(size: CGSize, colorSpace: CGColorSpace) -> CGContext? {
        let w = Int(round(size.width))
        let h = Int(round(size.height))
        guard w > 0, h > 0,
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1.0, y: -1.0)
        return ctx
    }

    private static func makeLine(text: String, font: CTFont, color: CGColor) -> CTLine {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        return CTLineCreateWithAttributedString(attr)
    }

    private static func drawTextLine(_ line: CTLine, at origin: CGPoint, in context: CGContext) {
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: 1.0, y: -1.0)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func cgColor(_ rgb: BentoRGB, in colorSpace: CGColorSpace) -> CGColor {
        CGColor(colorSpace: colorSpace, components: [rgb.r, rgb.g, rgb.b, rgb.a])
            ?? CGColor(gray: 0.5, alpha: 1.0)
    }
}
