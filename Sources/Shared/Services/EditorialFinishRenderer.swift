import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - GalleryLayoutGeometry

/// Geometrie-Ergebnis eines gerenderten Gallery-Prints (kompatibel zu `GalleryPrintRenderer.LayoutGeometry`).
public struct GalleryLayoutGeometry: Sendable {
    public let canvasSize: CGSize
    public let imageRect: CGRect
    public let topMargin: CGFloat
    public let bottomMargin: CGFloat
    public let leftMargin: CGFloat
    public let rightMargin: CGFloat
    public let captionAreaRect: CGRect

    public init(
        canvasSize: CGSize,
        imageRect: CGRect,
        topMargin: CGFloat,
        bottomMargin: CGFloat,
        leftMargin: CGFloat,
        rightMargin: CGFloat,
        captionAreaRect: CGRect
    ) {
        self.canvasSize = canvasSize
        self.imageRect = imageRect
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
        self.leftMargin = leftMargin
        self.rightMargin = rightMargin
        self.captionAreaRect = captionAreaRect
    }
}

// MARK: - EditorialFinishRenderer

/// Plattformneutraler Display-P3-Renderer für Gallery-Prints und sämtliche Editorial-/Share-Modi
/// (macOS & iOS ohne AppKit-Abhängigkeit).
public enum EditorialFinishRenderer {

    private static var displayP3ColorSpace: CGColorSpace {
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static let sharedCIContext: CIContext = {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: p3,
            .outputColorSpace: p3,
        ])
    }()

    // MARK: - Gallery Print Layout & Rendering

    public static func calculateGalleryLayout(
        imageSize: CGSize,
        config: GalleryPrintConfig,
        dpi: Double = 300.0,
        maxCanvasDimension: CGFloat? = nil
    ) -> GalleryLayoutGeometry {
        let isLandscape = config.orientation.isLandscape(forImageSize: imageSize)
        var canvasSize = config.paperSize.pixelSize(dpi: dpi, landscape: isLandscape, fallbackImageSize: imageSize)

        if let maxDim = maxCanvasDimension, maxDim > 0 {
            let scale = min(maxDim / canvasSize.width, maxDim / canvasSize.height)
            if scale < 1.0 {
                canvasSize = CGSize(
                    width: max(100, round(canvasSize.width * scale)),
                    height: max(100, round(canvasSize.height * scale))
                )
            }
        }

        let minDim = min(canvasSize.width, canvasSize.height)
        let baseMargin = max(20, round(minDim * CGFloat(config.marginScale)))

        let leftMargin = baseMargin
        let rightMargin = baseMargin
        let topMargin = baseMargin
        var bottomMargin = config.isExhibitionWeighted ? round(baseMargin * 1.45) : baseMargin
        if config.showTypography && (!config.titleText.isEmpty || !config.subtitleText.isEmpty || !config.dateLocationText.isEmpty) {
            bottomMargin += round(baseMargin * 0.35)
        }

        let availableWidth = max(50, canvasSize.width - leftMargin - rightMargin)
        let availableHeight = max(50, canvasSize.height - topMargin - bottomMargin)

        let imageAspect = imageSize.width / max(1, imageSize.height)
        let areaAspect = availableWidth / availableHeight

        let fittedWidth: CGFloat
        let fittedHeight: CGFloat
        if imageAspect > areaAspect {
            fittedWidth = availableWidth
            fittedHeight = round(availableWidth / imageAspect)
        } else {
            fittedHeight = availableHeight
            fittedWidth = round(availableHeight * imageAspect)
        }

        let imageX = leftMargin + round((availableWidth - fittedWidth) / 2.0)
        let imageY = topMargin + round((availableHeight - fittedHeight) / 2.0)
        let imageRect = CGRect(x: imageX, y: imageY, width: fittedWidth, height: fittedHeight)

        let captionHeight = max(20, canvasSize.height - imageRect.maxY)
        let captionRect = CGRect(
            x: leftMargin,
            y: imageRect.maxY + 8,
            width: availableWidth,
            height: max(10, captionHeight - 16)
        )

        return GalleryLayoutGeometry(
            canvasSize: canvasSize,
            imageRect: imageRect,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            leftMargin: leftMargin,
            rightMargin: rightMargin,
            captionAreaRect: captionRect
        )
    }

    public static func renderGalleryPrint(
        sourceCGImage: CGImage,
        config: GalleryPrintConfig,
        dpi: Double = 300.0,
        maxCanvasDimension: CGFloat? = nil
    ) -> CGImage? {
        renderGalleryPrintInternal(
            sourceCGImage: sourceCGImage,
            config: config,
            dpi: dpi,
            maxCanvasDimension: maxCanvasDimension,
            swatches: [],
            showAccentDot: false,
            extraMetaText: ""
        )
    }

    public static func exportGalleryData(
        sourceCGImage: CGImage,
        config: GalleryPrintConfig,
        dpi: Double = 300.0
    ) throws -> Data {
        switch config.exportFormat {
        case .pdf:
            return try generatePDF(sourceCGImage: sourceCGImage, config: config, dpi: dpi)
        case .jpeg:
            guard let rendered = renderGalleryPrint(sourceCGImage: sourceCGImage, config: config, dpi: dpi) else {
                throw rendererError(code: 1, message: "Konnte Druckbild nicht rendern")
            }
            return try exportJPEGData(from: rendered, dpi: dpi, quality: 0.95)
        case .tiff:
            return try generateTIFF(sourceCGImage: sourceCGImage, config: config, dpi: dpi)
        }
    }

    // MARK: - Single-Photo Editorial Rendering

    public static func renderSingle(
        source: CGImage,
        beforeImage: CGImage? = nil,
        config: EditorialFinishConfig,
        dpi: Double = 300,
        maxCanvasDimension: CGFloat? = nil
    ) -> CGImage? {
        switch config.style {
        case .galleryPrint:
            var printConfig = config.galleryPrint
            printConfig.barytaPaperTexture = printConfig.barytaPaperTexture || config.barytaPaperTexture
            let swatches = config.showColorSwatches
                ? ImagePaletteExtractor.extractSwatches(from: source, count: config.swatchCount)
                : []
            let extraMeta = combinedBadgeLine(config: config)
            return renderGalleryPrintInternal(
                sourceCGImage: source,
                config: printConfig,
                dpi: dpi,
                maxCanvasDimension: maxCanvasDimension,
                swatches: swatches,
                showAccentDot: config.showAccentDot,
                extraMetaText: extraMeta
            )

        case .swissMonograph:
            return renderSwissMonograph(source: source, config: config, maxCanvasDimension: maxCanvasDimension)

        case .negativeGate:
            return renderNegativeGate(source: source, config: config, maxCanvasDimension: maxCanvasDimension)

        case .cinemaStill:
            return renderCinemaStill(source: source, config: config, maxCanvasDimension: maxCanvasDimension)

        case .storyBackdrop9x16:
            return renderStoryBackdrop9x16(source: source, config: config, maxCanvasDimension: maxCanvasDimension)

        case .splitReveal:
            return renderSplitReveal(
                source: source,
                beforeImage: beforeImage,
                config: config,
                maxCanvasDimension: maxCanvasDimension
            )

        case .diptych, .contactStrip:
            return renderMulti(sources: [source], config: config, maxCanvasDimension: maxCanvasDimension)

        case .carouselSplit:
            let slideWidth: CGFloat
            if let maxDim = maxCanvasDimension, maxDim > 0 {
                slideWidth = max(160, round(maxDim * 0.8))
            } else {
                slideWidth = 1080
            }
            return renderCarouselSlides(source: source, config: config, slideWidth: slideWidth).first
        }
    }

    // MARK: - Multi-Photo Editorial Rendering (Diptych & Contact Strip)

    public static func renderMulti(
        sources: [CGImage],
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat? = nil
    ) -> CGImage? {
        guard let first = sources.first else { return nil }
        switch config.style {
        case .diptych:
            let pair = sources.count >= 2 ? Array(sources.prefix(2)) : [first, first]
            return renderDiptych(sources: pair, config: config, maxCanvasDimension: maxCanvasDimension)

        case .contactStrip:
            return renderContactStrip(sources: sources, config: config, maxCanvasDimension: maxCanvasDimension)

        default:
            return renderSingle(source: first, config: config, maxCanvasDimension: maxCanvasDimension)
        }
    }

    // MARK: - Carousel Split (4:5)

    public static func renderCarouselSlides(
        source: CGImage,
        config: EditorialFinishConfig,
        slideWidth: CGFloat = 1080
    ) -> [CGImage] {
        let clampedWidth = max(120, round(slideWidth))
        let slideHeight = round(clampedWidth * 5.0 / 4.0)
        let slideCount = min(4, max(2, config.carouselSlideCount))

        let panoramaWidth = Int(clampedWidth) * slideCount
        let panoramaHeight = Int(slideHeight)
        guard panoramaWidth > 0, panoramaHeight > 0 else { return [] }

        var slides: [CGImage] = []

        if let stripCtx = makeP3Context(width: panoramaWidth, height: panoramaHeight, flipped: true) {
            let bg = config.galleryPrint.mattingColor.rgb
            stripCtx.setFillColor(makeP3Color(r: bg.r, g: bg.g, b: bg.b, alpha: 1.0))
            stripCtx.fill(CGRect(x: 0, y: 0, width: panoramaWidth, height: panoramaHeight))

            if config.barytaPaperTexture || config.galleryPrint.barytaPaperTexture {
                drawBarytaTexture(in: stripCtx, rect: CGRect(x: 0, y: 0, width: panoramaWidth, height: panoramaHeight))
            }

            // Nahtloser Aspect-Fill über das gesamte Panorama-Band
            let stripSize = CGSize(width: CGFloat(panoramaWidth), height: CGFloat(panoramaHeight))
            let imgSize = CGSize(width: source.width, height: source.height)
            let fillRect = aspectFillRect(for: imgSize, in: CGRect(origin: .zero, size: stripSize))
            drawImage(source, in: stripCtx, rect: fillRect)

            if let fullStrip = stripCtx.makeImage() {
                for index in 0..<slideCount {
                    let cropRect = CGRect(
                        x: index * Int(clampedWidth),
                        y: 0,
                        width: Int(clampedWidth),
                        height: panoramaHeight
                    )
                    if let slice = fullStrip.cropping(to: cropRect) {
                        slides.append(slice)
                    }
                }
            }
        }

        if config.carouselIncludeRecipeCard,
           let recipeCard = renderRecipeCardSlide(
               source: source,
               config: config,
               width: Int(clampedWidth),
               height: panoramaHeight
           ) {
            slides.append(recipeCard)
        }

        return slides
    }

    // MARK: - JPEG Export

    public static func exportJPEGData(
        from cgImage: CGImage,
        dpi: Double = 300,
        quality: Double = 0.94
    ) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw rendererError(code: 2, message: "JPEG-Destination konnte nicht erstellt werden")
        }

        let clampedQuality = min(1.0, max(0.1, quality))
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality,
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]

        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw rendererError(code: 3, message: "JPEG konnte nicht finalisiert werden")
        }

        return data as Data
    }

    // MARK: - Private Gallery Print Core

    private static func renderGalleryPrintInternal(
        sourceCGImage: CGImage,
        config: GalleryPrintConfig,
        dpi: Double,
        maxCanvasDimension: CGFloat?,
        swatches: [EditorialSwatch],
        showAccentDot: Bool,
        extraMetaText: String
    ) -> CGImage? {
        let sourceSize = CGSize(width: sourceCGImage.width, height: sourceCGImage.height)
        let layout = calculateGalleryLayout(
            imageSize: sourceSize,
            config: config,
            dpi: dpi,
            maxCanvasDimension: maxCanvasDimension
        )

        let width = Int(layout.canvasSize.width)
        let height = Int(layout.canvasSize.height)
        guard width > 0, height > 0,
              let context = makeP3Context(width: width, height: height, flipped: true)
        else { return nil }

        let bg = config.mattingColor.rgb
        context.setFillColor(makeP3Color(r: bg.r, g: bg.g, blue: bg.b, alpha: 1.0))
        context.fill(CGRect(origin: .zero, size: layout.canvasSize))

        if config.barytaPaperTexture {
            drawBarytaTexture(in: context, rect: CGRect(origin: .zero, size: layout.canvasSize))
        }

        drawImage(sourceCGImage, in: context, rect: layout.imageRect)
        drawFrameEdge(in: context, imageRect: layout.imageRect, mattingColor: config.mattingColor, edgeStyle: config.edgeStyle)

        if config.showTypography {
            drawGalleryTypography(in: context, layout: layout, config: config, extraMetaText: extraMetaText)
        }

        if !swatches.isEmpty || showAccentDot {
            let rowY = layout.canvasSize.height - max(18, layout.bottomMargin * 0.25)
            drawSwatchesAndAccentDot(
                in: context,
                swatches: swatches,
                showAccentDot: showAccentDot,
                rightAlignedAtX: layout.imageRect.maxX,
                centerY: rowY,
                swatchSize: max(6, round(layout.canvasSize.width * 0.008))
            )
        }

        return context.makeImage()
    }

    // MARK: - Private Editorial Modes

    private static func renderSwissMonograph(
        source: CGImage,
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        let sourceSize = CGSize(width: source.width, height: source.height)
        let canvasSize = resolveCanvasSize(
            forImageSize: sourceSize,
            aspectPreset: config.aspectPreset,
            defaultRatio: nil,
            baseLongEdge: 2200,
            maxCanvasDimension: maxCanvasDimension
        )

        let width = Int(canvasSize.width)
        let height = Int(canvasSize.height)
        guard width > 0, height > 0,
              let ctx = makeP3Context(width: width, height: height, flipped: true)
        else { return nil }

        let mat = config.galleryPrint.mattingColor
        let bg = mat.rgb
        ctx.setFillColor(makeP3Color(r: bg.r, g: bg.g, blue: bg.b, alpha: 1.0))
        ctx.fill(CGRect(origin: .zero, size: canvasSize))

        if config.barytaPaperTexture || config.galleryPrint.barytaPaperTexture {
            drawBarytaTexture(in: ctx, rect: CGRect(origin: .zero, size: canvasSize))
        }

        let minDim = min(canvasSize.width, canvasSize.height)
        let sideMargin = max(24, round(minDim * 0.085))
        let topMargin = max(24, round(minDim * 0.08))
        let bottomFooter = max(68, round(canvasSize.height * 0.165))

        let photoBox = CGRect(
            x: sideMargin,
            y: topMargin,
            width: max(40, canvasSize.width - sideMargin * 2),
            height: max(40, canvasSize.height - topMargin - bottomFooter)
        )
        let imageRect = aspectFitRect(for: sourceSize, in: photoBox)

        drawSubtlePaperShadow(in: ctx, rect: imageRect, isDarkMat: isDark(mat))
        drawImage(source, in: ctx, rect: imageRect)
        drawFrameEdge(in: ctx, imageRect: imageRect, mattingColor: mat, edgeStyle: .thinKeyline)

        // Schweizer Editorial-Footer (links Typo mit Tabular Figures, rechts Swatches + Akzentpunkt)
        let footerTop = imageRect.maxY + max(16, round(minDim * 0.025))
        let textColor = mat.textColorRgb
        let baseFontSize = max(11, round(minDim * 0.017))

        var y = footerTop
        if !config.galleryPrint.titleText.isEmpty {
            let titleFont = makeEditorialFont(design: config.galleryPrint.fontDesign, size: baseFontSize * 1.4, bold: true)
            drawTextLine(
                config.galleryPrint.titleText,
                in: ctx,
                font: titleFont,
                color: makeP3Color(r: textColor.r, g: textColor.g, blue: textColor.b, alpha: 0.96),
                x: imageRect.minX,
                baselineY: y + baseFontSize * 1.25
            )
            y += baseFontSize * 1.8
        }

        let metaFont = makeEditorialFont(design: .minimalMono, size: baseFontSize * 0.82, bold: false)
        if !config.galleryPrint.subtitleText.isEmpty {
            drawTextLine(
                config.galleryPrint.subtitleText,
                in: ctx,
                font: metaFont,
                color: makeP3Color(r: textColor.r, g: textColor.g, blue: textColor.b, alpha: 0.72),
                x: imageRect.minX,
                baselineY: y + baseFontSize * 0.85
            )
            y += baseFontSize * 1.35
        }

        let bottomMeta = [config.galleryPrint.dateLocationText, combinedBadgeLine(config: config)]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
        if !bottomMeta.isEmpty {
            drawTextLine(
                bottomMeta,
                in: ctx,
                font: metaFont,
                color: makeP3Color(r: textColor.r, g: textColor.g, blue: textColor.b, alpha: 0.56),
                x: imageRect.minX,
                baselineY: y + baseFontSize * 0.85
            )
        }

        let swatches = config.showColorSwatches
            ? ImagePaletteExtractor.extractSwatches(from: source, count: config.swatchCount)
            : []
        let swatchSize = max(8, round(minDim * 0.015))
        drawSwatchesAndAccentDot(
            in: ctx,
            swatches: swatches,
            showAccentDot: config.showAccentDot,
            rightAlignedAtX: imageRect.maxX,
            centerY: footerTop + baseFontSize * 0.9,
            swatchSize: swatchSize
        )

        return ctx.makeImage()
    }

    private static func renderNegativeGate(
        source: CGImage,
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        let sourceSize = CGSize(width: source.width, height: source.height)
        let canvasSize = resolveCanvasSize(
            forImageSize: sourceSize,
            aspectPreset: config.aspectPreset,
            defaultRatio: nil,
            baseLongEdge: 2200,
            maxCanvasDimension: maxCanvasDimension
        )

        let width = Int(canvasSize.width)
        let height = Int(canvasSize.height)
        guard width > 0, height > 0,
              let ctx = makeP3Context(width: width, height: height, flipped: true)
        else { return nil }

        // Tiefes Archiv-Schwarz der Vergrößerer-Negativbühne
        ctx.setFillColor(makeP3Color(r: 0.035, g: 0.035, blue: 0.04, alpha: 1.0))
        ctx.fill(CGRect(origin: .zero, size: canvasSize))

        let minDim = min(canvasSize.width, canvasSize.height)
        let sideMargin = max(22, round(minDim * 0.06))
        let topMargin = max(24, round(minDim * 0.065))
        let bottomMargin = max(46, round(minDim * 0.115))

        let photoBox = CGRect(
            x: sideMargin,
            y: topMargin,
            width: max(40, canvasSize.width - sideMargin * 2),
            height: max(40, canvasSize.height - topMargin - bottomMargin)
        )
        let imageRect = aspectFitRect(for: sourceSize, in: photoBox)

        // Subtil abgefeilte Negativbühnen-Kante (leicht unregelmäßiger weißlich-grauer Lichtsaum außen)
        drawFiledNegativeGateBorder(in: ctx, imageRect: imageRect)
        drawImage(source, in: ctx, rect: imageRect)

        // Filmrand-Markierung & Mikro-EXIF außerhalb des Motivs
        let monoFont = makeEditorialFont(design: .minimalMono, size: max(10, round(minDim * 0.013)), bold: false)
        let labelColor = makeP3Color(r: 0.72, g: 0.70, blue: 0.66, alpha: 0.78)
        let frameNumberColor = makeP3Color(r: 0.85, g: 0.68, blue: 0.44, alpha: 0.75)

        drawTextLine(
            "36A",
            in: ctx,
            font: monoFont,
            color: frameNumberColor,
            x: imageRect.minX,
            baselineY: imageRect.minY - max(6, round(minDim * 0.01))
        )

        let leftFooter = config.galleryPrint.titleText.isEmpty ? config.lookBadgeText : config.galleryPrint.titleText
        let rightFooter = [config.galleryPrint.subtitleText, config.galleryPrint.dateLocationText]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")

        let footerY = imageRect.maxY + max(18, round(minDim * 0.036))
        if !leftFooter.isEmpty {
            drawTextLine(leftFooter.uppercased(), in: ctx, font: monoFont, color: labelColor, x: imageRect.minX, baselineY: footerY)
        }
        if !rightFooter.isEmpty {
            drawTextLine(
                rightFooter,
                in: ctx,
                font: monoFont,
                color: labelColor,
                rightAlignedAtX: imageRect.maxX,
                baselineY: footerY
            )
        }

        return ctx.makeImage()
    }

    private static func renderCinemaStill(
        source: CGImage,
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        let sourceSize = CGSize(width: source.width, height: source.height)
        let defaultAspect: CGFloat = 16.0 / 9.0
        let canvasSize = resolveCanvasSize(
            forImageSize: sourceSize,
            aspectPreset: config.aspectPreset,
            defaultRatio: defaultAspect,
            baseLongEdge: 2400,
            maxCanvasDimension: maxCanvasDimension
        )

        let width = Int(canvasSize.width)
        let height = Int(canvasSize.height)
        guard width > 0, height > 0,
              let ctx = makeP3Context(width: width, height: height, flipped: true)
        else { return nil }

        ctx.setFillColor(makeP3Color(r: 0.03, g: 0.03, blue: 0.035, alpha: 1.0))
        ctx.fill(CGRect(origin: .zero, size: canvasSize))

        let minDim = min(canvasSize.width, canvasSize.height)
        let sideMargin = max(16, round(canvasSize.width * 0.045))
        let maxW = max(40, canvasSize.width - sideMargin * 2)
        let maxH = max(40, canvasSize.height * 0.72)

        // Echtes 2.39:1 Scope-Fenster
        let scopeAspect: CGFloat = 2.39
        let scopeWidth: CGFloat
        let scopeHeight: CGFloat
        if maxW / maxH > scopeAspect {
            scopeHeight = maxH
            scopeWidth = round(maxH * scopeAspect)
        } else {
            scopeWidth = maxW
            scopeHeight = round(maxW / scopeAspect)
        }

        let scopeX = round((canvasSize.width - scopeWidth) / 2.0)
        let scopeY = round((canvasSize.height - scopeHeight) / 2.0) - round(minDim * 0.025)
        let scopeRect = CGRect(x: scopeX, y: max(16, scopeY), width: scopeWidth, height: scopeHeight)

        // Aspect-Fill in das 2.39:1 Scope-Rechteck
        ctx.saveGState()
        ctx.clip(to: scopeRect)
        let fillRect = aspectFillRect(for: sourceSize, in: scopeRect)
        drawImage(source, in: ctx, rect: fillRect)
        ctx.restoreGState()

        // Dezente Haarlinie um das Scope-Gate
        ctx.setStrokeColor(makeP3Color(r: 0.28, g: 0.28, blue: 0.30, alpha: 0.55))
        ctx.setLineWidth(1.0)
        ctx.stroke(scopeRect)

        // Untertitel / Kino-Metadaten unterhalb des Scope-Frames
        let subSize = max(11, round(minDim * 0.017))
        let subFont = makeEditorialFont(design: .modernSans, size: subSize, bold: false)
        let monoFont = makeEditorialFont(design: .minimalMono, size: max(10, subSize * 0.78), bold: false)

        let subtitleLine = config.galleryPrint.titleText.isEmpty
            ? [config.galleryPrint.dateLocationText, combinedBadgeLine(config: config)].filter { !$0.isEmpty }.joined(separator: "  ·  ")
            : config.galleryPrint.titleText

        if !subtitleLine.isEmpty {
            drawTextLine(
                subtitleLine,
                in: ctx,
                font: subFont,
                color: makeP3Color(r: 0.94, g: 0.92, blue: 0.86, alpha: 0.92),
                centeredInWidth: canvasSize.width,
                baselineY: scopeRect.maxY + max(20, subSize * 1.9)
            )
        }

        if !config.galleryPrint.subtitleText.isEmpty {
            drawTextLine(
                config.galleryPrint.subtitleText,
                in: ctx,
                font: monoFont,
                color: makeP3Color(r: 0.65, g: 0.65, blue: 0.68, alpha: 0.75),
                centeredInWidth: canvasSize.width,
                baselineY: scopeRect.maxY + max(36, subSize * 3.3)
            )
        }

        if config.showColorSwatches {
            let swatches = ImagePaletteExtractor.extractSwatches(from: source, count: config.swatchCount)
            drawSwatchesCentered(
                in: ctx,
                swatches: swatches,
                centerX: canvasSize.width / 2.0,
                centerY: min(canvasSize.height - 18, scopeRect.maxY + max(52, subSize * 4.7)),
                swatchSize: max(7, round(minDim * 0.013))
            )
        }

        return ctx.makeImage()
    }

    private static func renderStoryBackdrop9x16(
        source: CGImage,
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        var width: CGFloat = 1080
        var height: CGFloat = 1920
        if let maxDim = maxCanvasDimension, maxDim > 0, maxDim < height {
            let scale = maxDim / height
            height = max(160, round(height * scale))
            width = max(90, round(height * 9.0 / 16.0))
        }

        let w = Int(width)
        let h = Int(height)
        guard w > 0, h > 0,
              let ctx = makeP3Context(width: w, height: h, flipped: true)
        else { return nil }

        // 1. Frosted Ambient Backdrop aus dem Bild selbst in Display P3
        if let blurredBackdrop = makeFrostedBackdrop(from: source, targetSize: CGSize(width: width, height: height)) {
            drawImage(blurredBackdrop, in: ctx, rect: CGRect(x: 0, y: 0, width: width, height: height))
        } else {
            let bg = config.galleryPrint.mattingColor.rgb
            ctx.setFillColor(makeP3Color(r: bg.r, g: bg.g, blue: bg.b, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }

        // Ruhige Abdunklung für typografische Lesbarkeit
        ctx.setFillColor(makeP3Color(r: 0.04, g: 0.04, blue: 0.05, alpha: 0.34))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // 2. Crisp gerahmtes Hauptbild in der Mitte
        let marginX = round(width * 0.075)
        let topSpace = round(height * 0.13)
        let bottomSpace = round(height * 0.19)
        let photoBox = CGRect(
            x: marginX,
            y: topSpace,
            width: max(40, width - marginX * 2),
            height: max(40, height - topSpace - bottomSpace)
        )
        let imageRect = aspectFitRect(for: CGSize(width: source.width, height: source.height), in: photoBox)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: round(height * 0.008)),
            blur: round(width * 0.035),
            color: makeP3Color(r: 0, g: 0, blue: 0, alpha: 0.45)
        )
        ctx.setFillColor(makeP3Color(r: 0.08, g: 0.08, blue: 0.09, alpha: 1.0))
        ctx.fill(imageRect)
        ctx.restoreGState()

        drawImage(source, in: ctx, rect: imageRect)
        ctx.setStrokeColor(makeP3Color(r: 1.0, g: 1.0, blue: 1.0, alpha: 0.25))
        ctx.setLineWidth(1.0)
        ctx.stroke(imageRect)

        // 3. Typografie + Swatches unten
        let baseSize = max(12, round(width * 0.024))
        let titleFont = makeEditorialFont(design: config.galleryPrint.fontDesign, size: baseSize * 1.2, bold: true)
        let metaFont = makeEditorialFont(design: .minimalMono, size: max(10, baseSize * 0.78), bold: false)

        var y = imageRect.maxY + round(height * 0.032)
        if !config.galleryPrint.titleText.isEmpty {
            drawTextLine(
                config.galleryPrint.titleText,
                in: ctx,
                font: titleFont,
                color: makeP3Color(r: 0.96, g: 0.96, blue: 0.97, alpha: 0.95),
                centeredInWidth: width,
                baselineY: y
            )
            y += baseSize * 1.45
        }

        let metaText = [config.galleryPrint.dateLocationText, combinedBadgeLine(config: config)]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
        if !metaText.isEmpty {
            drawTextLine(
                metaText,
                in: ctx,
                font: metaFont,
                color: makeP3Color(r: 0.86, g: 0.86, blue: 0.88, alpha: 0.82),
                centeredInWidth: width,
                baselineY: y
            )
            y += baseSize * 1.3
        }

        if config.showColorSwatches {
            let swatches = ImagePaletteExtractor.extractSwatches(from: source, count: config.swatchCount)
            drawSwatchesCentered(
                in: ctx,
                swatches: swatches,
                centerX: width / 2.0,
                centerY: min(height - 24, y + baseSize * 0.6),
                swatchSize: max(8, round(width * 0.018)),
                circular: true
            )
        }

        return ctx.makeImage()
    }

    private static func renderSplitReveal(
        source: CGImage,
        beforeImage: CGImage?,
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        let sourceSize = CGSize(width: source.width, height: source.height)
        let canvasSize = resolveCanvasSize(
            forImageSize: sourceSize,
            aspectPreset: config.aspectPreset,
            defaultRatio: nil,
            baseLongEdge: 2000,
            maxCanvasDimension: maxCanvasDimension
        )

        let width = Int(canvasSize.width)
        let height = Int(canvasSize.height)
        guard width > 0, height > 0,
              let ctx = makeP3Context(width: width, height: height, flipped: true)
        else { return nil }

        let mat = config.galleryPrint.mattingColor
        let bg = mat.rgb
        ctx.setFillColor(makeP3Color(r: bg.r, g: bg.g, blue: bg.b, alpha: 1.0))
        ctx.fill(CGRect(origin: .zero, size: canvasSize))

        let minDim = min(canvasSize.width, canvasSize.height)
        let margin = max(20, round(minDim * 0.06))
        let footerH = max(36, round(minDim * 0.09))
        let photoBox = CGRect(
            x: margin,
            y: margin,
            width: max(40, canvasSize.width - margin * 2),
            height: max(40, canvasSize.height - margin - footerH)
        )
        let imageRect = aspectFitRect(for: sourceSize, in: photoBox)

        let splitFraction = CGFloat(min(0.9, max(0.1, config.splitRevealPosition)))
        let splitX = round(imageRect.minX + imageRect.width * splitFraction)

        let leftImage = beforeImage ?? source

        // Linke Hälfte: Before
        ctx.saveGState()
        ctx.clip(to: CGRect(x: imageRect.minX, y: imageRect.minY, width: splitX - imageRect.minX, height: imageRect.height))
        drawImage(leftImage, in: ctx, rect: imageRect)
        ctx.restoreGState()

        // Rechte Hälfte: Look (After)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: splitX, y: imageRect.minY, width: imageRect.maxX - splitX, height: imageRect.height))
        drawImage(source, in: ctx, rect: imageRect)
        ctx.restoreGState()

        // Split-Hairline
        ctx.saveGState()
        ctx.setStrokeColor(makeP3Color(r: 1.0, g: 1.0, blue: 1.0, alpha: 0.92))
        ctx.setLineWidth(max(1.5, round(minDim * 0.0025)))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: splitX, y: imageRect.minY))
        ctx.addLine(to: CGPoint(x: splitX, y: imageRect.maxY))
        ctx.strokePath()
        ctx.restoreGState()

        // Pill-Tags (ORIGINAL / LOOK)
        let tagFont = makeEditorialFont(design: .minimalMono, size: max(9, round(minDim * 0.015)), bold: true)
        let pad = max(10, round(minDim * 0.018))
        drawPillTag(config.splitRevealBeforeLabel, in: ctx, font: tagFont, x: imageRect.minX + pad, y: imageRect.minY + pad, alignRight: false)

        let afterLabel = config.lookBadgeText.isEmpty ? config.splitRevealAfterLabel : config.lookBadgeText
        drawPillTag(afterLabel, in: ctx, font: tagFont, x: imageRect.maxX - pad, y: imageRect.minY + pad, alignRight: true)

        // Footer
        let textRgb = mat.textColorRgb
        let metaFont = makeEditorialFont(design: .minimalMono, size: max(10, round(minDim * 0.014)), bold: false)
        let footerText = [config.galleryPrint.titleText, config.galleryPrint.subtitleText]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
        if !footerText.isEmpty {
            drawTextLine(
                footerText,
                in: ctx,
                font: metaFont,
                color: makeP3Color(r: textRgb.r, g: textRgb.g, blue: textRgb.b, alpha: 0.8),
                x: imageRect.minX,
                baselineY: imageRect.maxY + max(18, round(footerH * 0.55))
            )
        }

        return ctx.makeImage()
    }

    // MARK: - Private Multi Modes

    private static func renderDiptych(
        sources: [CGImage],
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        let imgA = sources[0]
        let imgB = sources.count > 1 ? sources[1] : sources[0]

        let defaultAspect: CGFloat = 16.0 / 10.0
        let canvasSize = resolveCanvasSize(
            forImageSize: CGSize(width: 2400, height: 1500),
            aspectPreset: config.aspectPreset,
            defaultRatio: defaultAspect,
            baseLongEdge: 2400,
            maxCanvasDimension: maxCanvasDimension
        )

        let w = Int(canvasSize.width)
        let h = Int(canvasSize.height)
        guard w > 0, h > 0,
              let ctx = makeP3Context(width: w, height: h, flipped: true)
        else { return nil }

        let mat = config.galleryPrint.mattingColor
        let bg = mat.rgb
        ctx.setFillColor(makeP3Color(r: bg.r, g: bg.g, blue: bg.b, alpha: 1.0))
        ctx.fill(CGRect(origin: .zero, size: canvasSize))

        if config.barytaPaperTexture || config.galleryPrint.barytaPaperTexture {
            drawBarytaTexture(in: ctx, rect: CGRect(origin: .zero, size: canvasSize))
        }

        let minDim = min(canvasSize.width, canvasSize.height)
        let marginX = max(24, round(canvasSize.width * 0.065))
        let marginTop = max(24, round(canvasSize.height * 0.09))
        let footerH = max(48, round(canvasSize.height * 0.14))
        let gap = max(14, round(canvasSize.width * 0.032))

        let slotWidth = max(40, floor((canvasSize.width - marginX * 2 - gap) / 2.0))
        let slotHeight = max(40, canvasSize.height - marginTop - footerH)

        let leftSlot = CGRect(x: marginX, y: marginTop, width: slotWidth, height: slotHeight)
        let rightSlot = CGRect(x: marginX + slotWidth + gap, y: marginTop, width: slotWidth, height: slotHeight)

        let rectA = aspectFitRect(for: CGSize(width: imgA.width, height: imgA.height), in: leftSlot)
        let rectB = aspectFitRect(for: CGSize(width: imgB.width, height: imgB.height), in: rightSlot)

        // Beide Bilder vertikal auf gemeinsame Mittelachse ausrichten
        let centerY = marginTop + slotHeight / 2.0
        let alignedA = CGRect(x: rectA.minX, y: round(centerY - rectA.height / 2.0), width: rectA.width, height: rectA.height)
        let alignedB = CGRect(x: rectB.minX, y: round(centerY - rectB.height / 2.0), width: rectB.width, height: rectB.height)

        drawImage(imgA, in: ctx, rect: alignedA)
        drawImage(imgB, in: ctx, rect: alignedB)
        drawFrameEdge(in: ctx, imageRect: alignedA, mattingColor: mat, edgeStyle: .thinKeyline)
        drawFrameEdge(in: ctx, imageRect: alignedB, mattingColor: mat, edgeStyle: .thinKeyline)

        // Gemeinsame Footer-Zeile
        let textRgb = mat.textColorRgb
        let monoFont = makeEditorialFont(design: .minimalMono, size: max(10, round(minDim * 0.016)), bold: false)
        let footerParts = [
            config.galleryPrint.titleText,
            config.galleryPrint.dateLocationText,
            config.galleryPrint.subtitleText,
        ].filter { !$0.isEmpty }
        let footerText = footerParts.isEmpty ? "DIPTYCHON · I / II" : footerParts.joined(separator: "  ·  ")

        drawTextLine(
            footerText,
            in: ctx,
            font: monoFont,
            color: makeP3Color(r: textRgb.r, g: textRgb.g, blue: textRgb.b, alpha: 0.78),
            centeredInWidth: canvasSize.width,
            baselineY: canvasSize.height - max(22, round(footerH * 0.42))
        )

        return ctx.makeImage()
    }

    private static func renderContactStrip(
        sources: [CGImage],
        config: EditorialFinishConfig,
        maxCanvasDimension: CGFloat?
    ) -> CGImage? {
        let frames = Array(sources.prefix(12))
        let count = frames.count
        guard count > 0 else { return nil }

        let columns: Int
        let rows: Int
        if count <= 3 {
            columns = count
            rows = 1
        } else if count <= 6 {
            columns = 3
            rows = 2
        } else {
            columns = 4
            rows = Int(ceil(Double(count) / 4.0))
        }

        let targetAspect: CGFloat = rows == 1 ? max(1.4, CGFloat(columns) * 0.85) : 4.0 / 3.0
        let canvasSize = resolveCanvasSize(
            forImageSize: CGSize(width: 2400, height: round(2400 / targetAspect)),
            aspectPreset: config.aspectPreset,
            defaultRatio: targetAspect,
            baseLongEdge: 2400,
            maxCanvasDimension: maxCanvasDimension
        )

        let w = Int(canvasSize.width)
        let h = Int(canvasSize.height)
        guard w > 0, h > 0,
              let ctx = makeP3Context(width: w, height: h, flipped: true)
        else { return nil }

        // Tiefes Archiv-Schwarz des Kontaktbogens
        ctx.setFillColor(makeP3Color(r: 0.04, g: 0.04, blue: 0.045, alpha: 1.0))
        ctx.fill(CGRect(origin: .zero, size: canvasSize))

        let minDim = min(canvasSize.width, canvasSize.height)
        let outerMarginX = max(22, round(canvasSize.width * 0.05))
        let outerMarginTop = max(24, round(canvasSize.height * 0.08))
        let footerH = max(44, round(canvasSize.height * 0.13))
        let gapX = max(12, round(canvasSize.width * 0.025))
        let gapY = max(24, round(canvasSize.height * 0.065))

        let cellW = max(30, floor((canvasSize.width - outerMarginX * 2 - gapX * CGFloat(columns - 1)) / CGFloat(columns)))
        let cellH = max(30, floor((canvasSize.height - outerMarginTop - footerH - gapY * CGFloat(rows - 1)) / CGFloat(rows)))

        let filmNumberFont = makeEditorialFont(design: .minimalMono, size: max(9, round(minDim * 0.015)), bold: false)
        let filmNumberColor = makeP3Color(r: 0.88, g: 0.68, blue: 0.36, alpha: 0.85)
        let heroIndex = min(max(0, config.contactHeroIndex), count - 1)

        for (index, img) in frames.enumerated() {
            let row = index / columns
            let col = index % columns

            let slotRect = CGRect(
                x: outerMarginX + CGFloat(col) * (cellW + gapX),
                y: outerMarginTop + CGFloat(row) * (cellH + gapY),
                width: cellW,
                height: cellH
            )
            let imageRect = aspectFitRect(for: CGSize(width: img.width, height: img.height), in: slotRect)
            drawImage(img, in: ctx, rect: imageRect)

            // Negativnummern: 14A, 15, 15A, 16, ...
            let numberText = filmFrameLabel(forIndex: index)
            drawTextLine(
                numberText,
                in: ctx,
                font: filmNumberFont,
                color: filmNumberColor,
                x: imageRect.minX,
                baselineY: imageRect.minY - max(4, round(minDim * 0.008))
            )

            // Roter Fettstift-Kringel (Magnum Grease Pencil) um das Hero-Bild
            if index == heroIndex {
                drawGreasePencilMark(in: ctx, around: imageRect, lineWidth: max(2.0, round(minDim * 0.0045)))
            }
        }

        // Kontaktbogen-Footer
        let footerFont = makeEditorialFont(design: .minimalMono, size: max(10, round(minDim * 0.016)), bold: false)
        let footerText = [
            config.galleryPrint.titleText.isEmpty ? "CONTACT SHEET" : config.galleryPrint.titleText.uppercased(),
            config.galleryPrint.dateLocationText,
            config.galleryPrint.subtitleText,
        ].filter { !$0.isEmpty }.joined(separator: "  ·  ")

        drawTextLine(
            footerText,
            in: ctx,
            font: footerFont,
            color: makeP3Color(r: 0.78, g: 0.78, blue: 0.78, alpha: 0.82),
            x: outerMarginX,
            baselineY: canvasSize.height - max(18, round(footerH * 0.4))
        )

        return ctx.makeImage()
    }

    private static func renderRecipeCardSlide(
        source: CGImage,
        config: EditorialFinishConfig,
        width: Int,
        height: Int
    ) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = makeP3Context(width: width, height: height, flipped: true)
        else { return nil }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let mat = config.galleryPrint.mattingColor
        let bg = mat.rgb
        ctx.setFillColor(makeP3Color(r: bg.r, g: bg.g, blue: bg.b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        if config.barytaPaperTexture || config.galleryPrint.barytaPaperTexture {
            drawBarytaTexture(in: ctx, rect: CGRect(x: 0, y: 0, width: w, height: h))
        }

        let margin = round(w * 0.09)
        let previewBox = CGRect(x: margin, y: margin, width: w - margin * 2, height: round(h * 0.52))
        let previewRect = aspectFitRect(for: CGSize(width: source.width, height: source.height), in: previewBox)
        drawImage(source, in: ctx, rect: previewRect)
        drawFrameEdge(in: ctx, imageRect: previewRect, mattingColor: mat, edgeStyle: .thinKeyline)

        let textRgb = mat.textColorRgb
        let baseFont = max(12, round(w * 0.025))
        let titleFont = makeEditorialFont(design: config.galleryPrint.fontDesign, size: baseFont * 1.35, bold: true)
        let monoFont = makeEditorialFont(design: .minimalMono, size: max(10, baseFont * 0.85), bold: false)

        var y = previewBox.maxY + round(h * 0.055)
        let headerTitle = config.galleryPrint.titleText.isEmpty ? "RECIPE & METADATA" : config.galleryPrint.titleText
        drawTextLine(
            headerTitle,
            in: ctx,
            font: titleFont,
            color: makeP3Color(r: textRgb.r, g: textRgb.g, blue: textRgb.b, alpha: 0.95),
            x: margin,
            baselineY: y
        )
        y += baseFont * 1.8

        let recipeLines = [
            config.lookBadgeText,
            config.galleryPrint.subtitleText,
            config.galleryPrint.dateLocationText,
            config.showSolarBadge ? config.solarBadgeText : "",
        ].filter { !$0.isEmpty }

        for line in recipeLines {
            drawTextLine(
                line,
                in: ctx,
                font: monoFont,
                color: makeP3Color(r: textRgb.r, g: textRgb.g, blue: textRgb.b, alpha: 0.74),
                x: margin,
                baselineY: y
            )
            y += baseFont * 1.35
        }

        if config.showColorSwatches {
            let swatches = ImagePaletteExtractor.extractSwatches(from: source, count: config.swatchCount)
            drawSwatchesAndAccentDot(
                in: ctx,
                swatches: swatches,
                showAccentDot: config.showAccentDot,
                rightAlignedAtX: w - margin,
                centerY: h - margin,
                swatchSize: max(12, round(w * 0.026))
            )
        }

        return ctx.makeImage()
    }

    // MARK: - CoreGraphics & CoreImage Primitives

    private static func makeP3Context(width: Int, height: Int, flipped: Bool) -> CGContext? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: displayP3ColorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        if flipped {
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1.0, y: -1.0)
        }
        return ctx
    }

    private static func makeP3Color(r: Double, g: Double, blue b: Double, alpha: Double = 1.0) -> CGColor {
        CGColor(colorSpace: displayP3ColorSpace, components: [r, g, b, alpha])
            ?? CGColor(red: r, green: g, blue: b, alpha: alpha)
    }

    private static func makeP3Color(r: Double, g: Double, b: Double, alpha: Double = 1.0) -> CGColor {
        makeP3Color(r: r, g: g, blue: b, alpha: alpha)
    }

    private static func drawImage(_ image: CGImage, in context: CGContext, rect: CGRect) {
        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1.0, y: -1.0)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    private static func drawFrameEdge(
        in context: CGContext,
        imageRect: CGRect,
        mattingColor: PassepartoutColor,
        edgeStyle: FrameEdgeStyle
    ) {
        switch edgeStyle {
        case .none:
            break

        case .innerBevel:
            let bevel = mattingColor.bevelRgb
            let lineWidth: CGFloat = max(1.5, round(min(imageRect.width, imageRect.height) * 0.003))

            context.saveGState()
            context.setLineWidth(lineWidth)
            context.setStrokeColor(makeP3Color(r: bevel.shadow.r, g: bevel.shadow.g, blue: bevel.shadow.b, alpha: 0.8))

            context.beginPath()
            context.move(to: CGPoint(x: imageRect.minX - lineWidth / 2, y: imageRect.minY - lineWidth))
            context.addLine(to: CGPoint(x: imageRect.minX - lineWidth / 2, y: imageRect.maxY + lineWidth))
            context.strokePath()

            context.beginPath()
            context.move(to: CGPoint(x: imageRect.minX - lineWidth, y: imageRect.minY - lineWidth / 2))
            context.addLine(to: CGPoint(x: imageRect.maxX + lineWidth, y: imageRect.minY - lineWidth / 2))
            context.strokePath()

            context.setStrokeColor(makeP3Color(r: bevel.highlight.r, g: bevel.highlight.g, blue: bevel.highlight.b, alpha: 0.7))

            context.beginPath()
            context.move(to: CGPoint(x: imageRect.maxX + lineWidth / 2, y: imageRect.minY - lineWidth))
            context.addLine(to: CGPoint(x: imageRect.maxX + lineWidth / 2, y: imageRect.maxY + lineWidth))
            context.strokePath()

            context.beginPath()
            context.move(to: CGPoint(x: imageRect.minX - lineWidth, y: imageRect.maxY + lineWidth / 2))
            context.addLine(to: CGPoint(x: imageRect.maxX + lineWidth, y: imageRect.maxY + lineWidth / 2))
            context.strokePath()
            context.restoreGState()

        case .thinKeyline:
            context.saveGState()
            let stroke = isDark(mattingColor)
                ? makeP3Color(r: 0.4, g: 0.4, blue: 0.42, alpha: 0.75)
                : makeP3Color(r: 0.2, g: 0.2, blue: 0.22, alpha: 0.45)
            context.setStrokeColor(stroke)
            context.setLineWidth(1.0)
            context.stroke(imageRect.insetBy(dx: -1, dy: -1))
            context.restoreGState()
        }
    }

    private static func drawSubtlePaperShadow(in context: CGContext, rect: CGRect, isDarkMat: Bool) {
        guard !isDarkMat else { return }
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 3),
            blur: 10,
            color: makeP3Color(r: 0, g: 0, blue: 0, alpha: 0.14)
        )
        context.setFillColor(makeP3Color(r: 1, g: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.restoreGState()
    }

    /// Subtile, deterministische Baryt-Papiertextur auf dem Karton.
    private static func drawBarytaTexture(in context: CGContext, rect: CGRect) {
        guard let tile = barytaNoiseTile else { return }
        context.saveGState()
        context.setAlpha(0.045)
        context.setBlendMode(.softLight)
        context.draw(tile, in: CGRect(x: 0, y: 0, width: 128, height: 128), byTiling: true)
        context.restoreGState()
    }

    private static let barytaNoiseTile: CGImage? = {
        let size = 128
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let val = UInt8(110 + ((state >> 32) % 36))
            pixels[i] = val
            pixels[i + 1] = val
            pixels[i + 2] = UInt8(max(0, Int(val) - 2))
            pixels[i + 3] = 255
        }

        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return pixels.withUnsafeMutableBytes { rawPtr -> CGImage? in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: size,
                      height: size,
                      bitsPerComponent: 8,
                      bytesPerRow: size * 4,
                      space: p3,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return nil }
            return ctx.makeImage()
        }
    }()

    private static func drawFiledNegativeGateBorder(in context: CGContext, imageRect: CGRect) {
        context.saveGState()
        let borderThickness = max(1.5, round(min(imageRect.width, imageRect.height) * 0.003))
        let outer = imageRect.insetBy(dx: -borderThickness, dy: -borderThickness)

        // Feiner leicht organischer Handfeil-Saum entlang des Vollbild-Negativs
        let path = CGMutablePath()
        let jitter = max(0.6, borderThickness * 0.45)
        path.move(to: CGPoint(x: outer.minX, y: outer.minY))
        path.addLine(to: CGPoint(x: outer.midX, y: outer.minY - jitter * 0.5))
        path.addLine(to: CGPoint(x: outer.maxX, y: outer.minY + jitter * 0.3))
        path.addLine(to: CGPoint(x: outer.maxX + jitter * 0.4, y: outer.midY))
        path.addLine(to: CGPoint(x: outer.maxX, y: outer.maxY))
        path.addLine(to: CGPoint(x: outer.midX, y: outer.maxY + jitter * 0.5))
        path.addLine(to: CGPoint(x: outer.minX - jitter * 0.3, y: outer.maxY))
        path.addLine(to: CGPoint(x: outer.minX, y: outer.midY))
        path.closeSubpath()

        context.setStrokeColor(makeP3Color(r: 0.78, g: 0.77, blue: 0.74, alpha: 0.38))
        context.setLineWidth(borderThickness)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private static func drawGreasePencilMark(in context: CGContext, around rect: CGRect, lineWidth: CGFloat) {
        context.saveGState()
        let inset = rect.insetBy(dx: -lineWidth * 1.4, dy: -lineWidth * 1.4)
        let cx = inset.midX
        let cy = inset.midY
        let rx = inset.width * 0.54
        let ry = inset.height * 0.54

        let path = CGMutablePath()
        let steps = 48
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            let angle = t * Double.pi * 2.09 - 0.35
            let wobble = 1.0 + 0.025 * sin(angle * 3.0)
            let px = cx + CGFloat(cos(angle)) * rx * CGFloat(wobble)
            let py = cy + CGFloat(sin(angle)) * ry * CGFloat(wobble)
            if step == 0 {
                path.move(to: CGPoint(x: px, y: py))
            } else {
                path.addLine(to: CGPoint(x: px, y: py))
            }
        }

        context.setStrokeColor(makeP3Color(r: 0.85, g: 0.22, blue: 0.16, alpha: 0.88))
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private static func makeFrostedBackdrop(from source: CGImage, targetSize: CGSize) -> CGImage? {
        let ciInput = CIImage(cgImage: source)
        let srcExtent = ciInput.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else { return nil }

        let scaleX = targetSize.width / srcExtent.width
        let scaleY = targetSize.height / srcExtent.height
        let scale = max(scaleX, scaleY)

        let scaled = ciInput.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let cropOriginX = scaled.extent.midX - targetSize.width / 2.0
        let cropOriginY = scaled.extent.midY - targetSize.height / 2.0
        let targetRect = CGRect(x: cropOriginX, y: cropOriginY, width: targetSize.width, height: targetSize.height)

        let clamped = scaled.clampedToExtent()
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = clamped
        blur.radius = Float(max(24, min(targetSize.width, targetSize.height) * 0.055))

        let colorControls = CIFilter.colorControls()
        colorControls.inputImage = blur.outputImage
        colorControls.saturation = 0.45
        colorControls.brightness = -0.06
        colorControls.contrast = 0.92

        guard let output = colorControls.outputImage?.cropped(to: targetRect) else { return nil }
        return sharedCIContext.createCGImage(output, from: targetRect, format: .RGBA8, colorSpace: displayP3ColorSpace)
    }

    // MARK: - Swatches & Typography Helpers

    private static func drawSwatchesAndAccentDot(
        in context: CGContext,
        swatches: [EditorialSwatch],
        showAccentDot: Bool,
        rightAlignedAtX rightX: CGFloat,
        centerY: CGFloat,
        swatchSize: CGFloat
    ) {
        let gap = max(4, round(swatchSize * 0.45))
        var cursorX = rightX

        if showAccentDot {
            let dotRadius = max(2.2, swatchSize * 0.28)
            cursorX -= dotRadius * 2
            context.saveGState()
            context.setFillColor(makeP3Color(r: 0.84, g: 0.16, blue: 0.14, alpha: 0.92))
            context.fillEllipse(in: CGRect(x: cursorX, y: centerY - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
            context.restoreGState()
            cursorX -= gap * 1.5
        }

        for swatch in swatches.reversed() {
            cursorX -= swatchSize
            let rect = CGRect(x: cursorX, y: centerY - swatchSize / 2.0, width: swatchSize, height: swatchSize)
            context.saveGState()
            context.setFillColor(makeP3Color(r: swatch.r, g: swatch.g, blue: swatch.b, alpha: 1.0))
            context.fill(rect)
            context.setStrokeColor(makeP3Color(r: 0.5, g: 0.5, blue: 0.5, alpha: 0.22))
            context.setLineWidth(0.75)
            context.stroke(rect)
            context.restoreGState()
            cursorX -= gap
        }
    }

    private static func drawSwatchesCentered(
        in context: CGContext,
        swatches: [EditorialSwatch],
        centerX: CGFloat,
        centerY: CGFloat,
        swatchSize: CGFloat,
        circular: Bool = false
    ) {
        guard !swatches.isEmpty else { return }
        let gap = max(4, round(swatchSize * 0.5))
        let totalW = CGFloat(swatches.count) * swatchSize + CGFloat(swatches.count - 1) * gap
        var x = centerX - totalW / 2.0

        for swatch in swatches {
            let rect = CGRect(x: x, y: centerY - swatchSize / 2.0, width: swatchSize, height: swatchSize)
            context.saveGState()
            context.setFillColor(makeP3Color(r: swatch.r, g: swatch.g, blue: swatch.b, alpha: 1.0))
            if circular {
                context.fillEllipse(in: rect)
            } else {
                context.fill(rect)
            }
            context.restoreGState()
            x += swatchSize + gap
        }
    }

    private static func drawPillTag(
        _ text: String,
        in context: CGContext,
        font: CTFont,
        x: CGFloat,
        y: CGFloat,
        alignRight: Bool
    ) {
        guard !text.isEmpty else { return }
        let color = makeP3Color(r: 0.96, g: 0.96, blue: 0.96, alpha: 0.95)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
        guard let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)
        let textW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let fontSize = CTFontGetSize(font)

        let padX = fontSize * 0.7
        let padY = fontSize * 0.35
        let pillW = textW + padX * 2
        let pillH = fontSize + padY * 2
        let pillX = alignRight ? (x - pillW) : x
        let pillRect = CGRect(x: pillX, y: y, width: pillW, height: pillH)

        context.saveGState()
        let path = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
        context.setFillColor(makeP3Color(r: 0.08, g: 0.08, blue: 0.09, alpha: 0.68))
        context.addPath(path)
        context.fillPath()
        context.restoreGState()

        drawTextLine(
            text,
            in: context,
            font: font,
            color: color,
            x: pillRect.minX + padX,
            baselineY: pillRect.minY + padY + fontSize * 0.82
        )
    }

    private static func drawGalleryTypography(
        in context: CGContext,
        layout: GalleryLayoutGeometry,
        config: GalleryPrintConfig,
        extraMetaText: String
    ) {
        guard !config.titleText.isEmpty || !config.subtitleText.isEmpty || !config.dateLocationText.isEmpty || !extraMetaText.isEmpty else {
            return
        }

        let textRgb = config.mattingColor.textColorRgb
        let baseFontSize = max(11, round(layout.canvasSize.width * 0.015))

        let titleFont = makeEditorialFont(design: config.fontDesign, size: baseFontSize * 1.35, bold: true)
        let metaFont = makeEditorialFont(design: config.fontDesign, size: baseFontSize * 0.9, bold: false)

        let captionRect = layout.captionAreaRect
        let startY = captionRect.minY + 6

        let drawBlock = { (offsetY: CGFloat, color: (r: Double, g: Double, b: Double), alpha: CGFloat) in
            var lineY = startY + offsetY

            if !config.titleText.isEmpty {
                let titleColor = makeP3Color(r: color.r, g: color.g, blue: color.b, alpha: alpha)
                if config.alignment == .center {
                    drawTextLine(
                        config.titleText.uppercased(),
                        in: context,
                        font: titleFont,
                        color: titleColor,
                        centeredInRect: captionRect,
                        baselineY: lineY + baseFontSize * 1.3
                    )
                } else {
                    drawTextLine(
                        config.titleText.uppercased(),
                        in: context,
                        font: titleFont,
                        color: titleColor,
                        x: captionRect.minX,
                        baselineY: lineY + baseFontSize * 1.3
                    )
                }
                lineY += baseFontSize * 1.7
            }

            if !config.subtitleText.isEmpty {
                let metaColor = makeP3Color(r: color.r, g: color.g, blue: color.b, alpha: alpha * 0.75)
                if config.alignment == .splitExif && !config.titleText.isEmpty {
                    drawTextLine(
                        config.subtitleText,
                        in: context,
                        font: metaFont,
                        color: metaColor,
                        rightAlignedAtX: captionRect.maxX,
                        baselineY: startY + offsetY + baseFontSize * 1.3
                    )
                } else if config.alignment == .center {
                    drawTextLine(
                        config.subtitleText,
                        in: context,
                        font: metaFont,
                        color: metaColor,
                        centeredInRect: captionRect,
                        baselineY: lineY + baseFontSize * 0.9
                    )
                    lineY += baseFontSize * 1.4
                } else {
                    drawTextLine(
                        config.subtitleText,
                        in: context,
                        font: metaFont,
                        color: metaColor,
                        x: captionRect.minX,
                        baselineY: lineY + baseFontSize * 0.9
                    )
                    lineY += baseFontSize * 1.4
                }
            }

            let dateMeta = [config.dateLocationText, extraMetaText]
                .filter { !$0.isEmpty }
                .joined(separator: "  •  ")
            if !dateMeta.isEmpty {
                let dateColor = makeP3Color(r: color.r, g: color.g, blue: color.b, alpha: alpha * 0.6)
                drawTextLine(
                    dateMeta,
                    in: context,
                    font: metaFont,
                    color: dateColor,
                    centeredInRect: captionRect,
                    baselineY: lineY + baseFontSize * 0.8
                )
            }
        }

        if config.embossEffect {
            let darkMat = isDark(config.mattingColor)
            let embossColor = darkMat ? (r: 0.0, g: 0.0, b: 0.0) : (r: 1.0, g: 1.0, b: 1.0)
            drawBlock(1.0, embossColor, darkMat ? 0.6 : 0.7)
        }

        drawBlock(0.0, textRgb, 1.0)
    }

    // MARK: - Platform-Neutral CoreText Font Factory

    private static func makeEditorialFont(design: GalleryFontDesign, size: CGFloat, bold: Bool) -> CTFont {
        let baseFont: CTFont
        switch design {
        case .classicSerif:
            let traits: [CFString: Any] = [
                kCTFontSymbolicTrait: CTFontStylisticClass.transitionalSerifsClass.rawValue
            ]
            let desc = CTFontDescriptorCreateWithAttributes([
                kCTFontTraitsAttribute: traits,
                kCTFontSizeAttribute: size,
            ] as CFDictionary)
            let candidate = CTFontCreateWithFontDescriptor(desc, size, nil)
            baseFont = applyBoldIfNeeded(candidate, size: size, bold: bold)

        case .modernSans:
            let uiType: CTFontUIFontType = bold ? .emphasizedSystem : .system
            baseFont = CTFontCreateUIFontForLanguage(uiType, size, nil)
                ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)

        case .minimalMono:
            let fixed = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
                ?? CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
            baseFont = applyBoldIfNeeded(fixed, size: size, bold: bold)
        }

        // Tabular-Ziffern aktivieren für saubere Ausrichtung in EXIF- und Datumsspalten
        let tabularDescriptor = CTFontDescriptorCreateCopyWithFeature(
            CTFontCopyFontDescriptor(baseFont),
            kNumberSpacingType as CFNumber,
            kMonospacedNumbersSelector as CFNumber
        )
        return CTFontCreateWithFontDescriptor(tabularDescriptor, size, nil)
    }

    private static func applyBoldIfNeeded(_ font: CTFont, size: CGFloat, bold: Bool) -> CTFont {
        guard bold else { return font }
        return CTFontCreateCopyWithSymbolicTraits(font, size, nil, .boldTrait, .boldTrait) ?? font
    }

    private static func drawTextLine(
        _ text: String,
        in context: CGContext,
        font: CTFont,
        color: CGColor,
        x: CGFloat,
        baselineY: CGFloat
    ) {
        guard !text.isEmpty else { return }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        guard let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)

        context.saveGState()
        context.translateBy(x: x, y: baselineY)
        context.scaleBy(x: 1.0, y: -1.0)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func drawTextLine(
        _ text: String,
        in context: CGContext,
        font: CTFont,
        color: CGColor,
        centeredInWidth width: CGFloat,
        baselineY: CGFloat
    ) {
        drawTextLine(
            text,
            in: context,
            font: font,
            color: color,
            centeredInRect: CGRect(x: 0, y: 0, width: width, height: 0),
            baselineY: baselineY
        )
    }

    private static func drawTextLine(
        _ text: String,
        in context: CGContext,
        font: CTFont,
        color: CGColor,
        centeredInRect rect: CGRect,
        baselineY: CGFloat
    ) {
        guard !text.isEmpty else { return }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        guard let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let textX = rect.minX + max(0, (rect.width - textWidth) / 2.0)

        context.saveGState()
        context.translateBy(x: textX, y: baselineY)
        context.scaleBy(x: 1.0, y: -1.0)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func drawTextLine(
        _ text: String,
        in context: CGContext,
        font: CTFont,
        color: CGColor,
        rightAlignedAtX rightX: CGFloat,
        baselineY: CGFloat
    ) {
        guard !text.isEmpty else { return }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        guard let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attrStr)
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))

        context.saveGState()
        context.translateBy(x: rightX - textWidth, y: baselineY)
        context.scaleBy(x: 1.0, y: -1.0)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    // MARK: - Geometry & Formatting Helpers

    private static func resolveCanvasSize(
        forImageSize imageSize: CGSize,
        aspectPreset: EditorialAspectPreset,
        defaultRatio: CGFloat?,
        baseLongEdge: CGFloat,
        maxCanvasDimension: CGFloat?
    ) -> CGSize {
        let ratio: CGFloat
        if let fixed = aspectPreset.aspectRatio {
            ratio = fixed
        } else if let defaultRatio {
            ratio = defaultRatio
        } else {
            let w = max(1, imageSize.width)
            let h = max(1, imageSize.height)
            ratio = w / h
        }

        let targetLong = max(200, min(baseLongEdge, maxCanvasDimension ?? baseLongEdge))
        let rawW: CGFloat
        let rawH: CGFloat
        if ratio >= 1.0 {
            rawW = targetLong
            rawH = round(targetLong / ratio)
        } else {
            rawH = targetLong
            rawW = round(targetLong * ratio)
        }
        return CGSize(width: max(120, rawW), height: max(120, rawH))
    }

    private static func aspectFitRect(for sourceSize: CGSize, in bounds: CGRect) -> CGRect {
        let imgAspect = max(1, sourceSize.width) / max(1, sourceSize.height)
        let areaAspect = max(1, bounds.width) / max(1, bounds.height)
        let w: CGFloat
        let h: CGFloat
        if imgAspect > areaAspect {
            w = bounds.width
            h = round(bounds.width / imgAspect)
        } else {
            h = bounds.height
            w = round(bounds.height * imgAspect)
        }
        return CGRect(
            x: bounds.minX + round((bounds.width - w) / 2.0),
            y: bounds.minY + round((bounds.height - h) / 2.0),
            width: w,
            height: h
        )
    }

    private static func aspectFillRect(for sourceSize: CGSize, in bounds: CGRect) -> CGRect {
        let imgAspect = max(1, sourceSize.width) / max(1, sourceSize.height)
        let areaAspect = max(1, bounds.width) / max(1, bounds.height)
        let w: CGFloat
        let h: CGFloat
        if imgAspect > areaAspect {
            h = bounds.height
            w = round(bounds.height * imgAspect)
        } else {
            w = bounds.width
            h = round(bounds.width / imgAspect)
        }
        return CGRect(
            x: bounds.minX + round((bounds.width - w) / 2.0),
            y: bounds.minY + round((bounds.height - h) / 2.0),
            width: w,
            height: h
        )
    }

    private static func isDark(_ color: PassepartoutColor) -> Bool {
        color == .archivalBlack || color == .slateGray
    }

    private static func combinedBadgeLine(config: EditorialFinishConfig) -> String {
        var parts: [String] = []
        if !config.lookBadgeText.isEmpty {
            parts.append(config.lookBadgeText)
        }
        if config.showSolarBadge, !config.solarBadgeText.isEmpty {
            parts.append(config.solarBadgeText)
        }
        return parts.joined(separator: "  ·  ")
    }

    private static func filmFrameLabel(forIndex index: Int) -> String {
        let baseFrame = 14 + (index + 1) / 2
        return index % 2 == 0 ? "\(baseFrame)A" : "\(baseFrame)"
    }

    // MARK: - TIFF & PDF Helpers

    private static func generateTIFF(sourceCGImage: CGImage, config: GalleryPrintConfig, dpi: Double) throws -> Data {
        guard let renderedImage = renderGalleryPrint(sourceCGImage: sourceCGImage, config: config, dpi: dpi) else {
            throw rendererError(code: 1, message: "Konnte Druckbild nicht rendern")
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else {
            throw rendererError(code: 2, message: "TIFF-Destination konnte nicht erstellt werden")
        }

        let tiffDict: [CFString: Any] = [
            kCGImagePropertyTIFFXResolution: dpi,
            kCGImagePropertyTIFFYResolution: dpi,
            kCGImagePropertyTIFFResolutionUnit: 2,
        ]
        let options: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImagePropertyTIFFDictionary: tiffDict,
        ]

        CGImageDestinationAddImage(destination, renderedImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw rendererError(code: 3, message: "TIFF konnte nicht finalisiert werden")
        }
        return data as Data
    }

    private static func generatePDF(sourceCGImage: CGImage, config: GalleryPrintConfig, dpi: Double) throws -> Data {
        guard let renderedImage = renderGalleryPrint(sourceCGImage: sourceCGImage, config: config, dpi: dpi) else {
            throw rendererError(code: 1, message: "Konnte Druckbild nicht rendern")
        }

        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData) else {
            throw rendererError(code: 4, message: "PDF Consumer konnte nicht erstellt werden")
        }

        let ptScale = 72.0 / dpi
        let pageWidthPt = CGFloat(renderedImage.width) * ptScale
        let pageHeightPt = CGFloat(renderedImage.height) * ptScale
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidthPt, height: pageHeightPt)

        guard let pdfContext = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw rendererError(code: 5, message: "PDF Context konnte nicht erstellt werden")
        }

        pdfContext.beginPage(mediaBox: &mediaBox)
        pdfContext.draw(renderedImage, in: mediaBox)
        pdfContext.endPage()
        pdfContext.closePDF()
        return pdfData as Data
    }

    private static func rendererError(code: Int, message: String) -> NSError {
        NSError(domain: "EditorialFinishRenderer", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
