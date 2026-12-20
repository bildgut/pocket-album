import Foundation
import CoreGraphics
import CoreImage
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Optionale Zusatzdaten aus Bildanalyse & Karte für das Rendering im Bento- & Instagram-Studio.
struct BentoRenderContext: Sendable {
    var photos: [BentoPhotoInput] = []
    var saliencyById: [String: CGPoint] = [:]
    var adaptivePalette: BentoAdaptivePalette? = nil
    var adaptiveDarkPalette: BentoAdaptivePalette? = nil
    var dominantColors: [BentoRGB] = []
    var heroForegroundMask: CGImage? = nil
    var mapSnapshot: CGImage? = nil
    var isPreview: Bool = false

    static let empty = BentoRenderContext()
}

/// Plattformneutraler CoreGraphics-Renderer für Bento-Collagen und alle erweiterten
/// Instagram-Designs (EXIF-Galerie, Magazin-Cover mit Tiefe, Farbpalette, Analog-Film,
/// Kino-Streifen, Polaroid-Tisch und nahtlose Carousels).
enum BentoCollageRenderer {

    enum RenderError: LocalizedError {
        case renderFailed
        case encodeFailed

        var errorDescription: String? {
            switch self {
            case .renderFailed: return "Das Design konnte nicht gerendert werden."
            case .encodeFailed: return "Das Design konnte nicht exportiert werden."
            }
        }
    }

    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    // MARK: - Orientierte Bild-Dekodierung (speichersparsam)

    static func decodeOrientedCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: - Aspect-Fill-Beschnitt (Saliency + manueller Slot-Crop)

    static func aspectFillCropRect(imageSize: CGSize, targetSize: CGSize) -> CGRect {
        aspectFillCropRect(
            imageSize: imageSize,
            targetSize: targetSize,
            focusPoint: CGPoint(x: 0.5, y: 0.5),
            crop: .identity
        )
    }

    static func aspectFillCropRect(
        imageSize: CGSize,
        targetSize: CGSize,
        focusPoint: CGPoint,
        crop: BentoSlotCrop
    ) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              targetSize.width > 0, targetSize.height > 0 else {
            return CGRect(origin: .zero, size: imageSize)
        }
        let imageAspect = imageSize.width / imageSize.height
        let targetAspect = targetSize.width / targetSize.height
        let zoom = CGFloat(BentoSlotCrop.clampZoom(crop.zoom))

        let baseWidth: CGFloat
        let baseHeight: CGFloat
        if imageAspect > targetAspect {
            baseHeight = imageSize.height
            baseWidth = imageSize.height * targetAspect
        } else {
            baseWidth = imageSize.width
            baseHeight = imageSize.width / targetAspect
        }

        let cropWidth = max(4, baseWidth / zoom)
        let cropHeight = max(4, baseHeight / zoom)
        let maxX = max(0, imageSize.width - cropWidth)
        let maxY = max(0, imageSize.height - cropHeight)

        let focusX = min(1.0, max(0.0, focusPoint.x))
        let focusY = min(1.0, max(0.0, focusPoint.y))

        let desiredCenterX = focusX * imageSize.width - CGFloat(crop.offsetX) * (maxX * 0.5)
        let desiredCenterY = focusY * imageSize.height - CGFloat(crop.offsetY) * (maxY * 0.5)

        let x = min(maxX, max(0, desiredCenterX - cropWidth / 2.0))
        let y = min(maxY, max(0, desiredCenterY - cropHeight / 2.0))

        return CGRect(x: x, y: y, width: cropWidth, height: cropHeight).integral
    }

    // MARK: - Haupt-Rendering (einheitlich für Preview & Export)

    static func renderWithLayout(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat = 2048,
        renderContext: BentoRenderContext = .empty
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let count = max(1, min(BentoCollageLimits.maxPhotos, images.count))

        switch config.style {
        case .bento:
            let aspectRatios: [CGFloat] = images.prefix(count).map { img in
                guard let img, img.height > 0 else { return 1.0 }
                return CGFloat(img.width) / CGFloat(img.height)
            }
            let wantsMap = config.metadata.showMapTile
                && (renderContext.mapSnapshot != nil || renderContext.photos.contains(where: \.hasCoordinate))
                && count < BentoCollageLimits.maxPhotos
            let layout = BentoLayoutEngine.calculateLayout(
                photoCount: count,
                config: config,
                maxDimension: maxDimension,
                photoAspectRatios: aspectRatios,
                includeMapTile: wantsMap
            )
            guard let img = renderBentoGrid(images: images, config: config, layout: layout, context: renderContext) else {
                return nil
            }
            return (img, layout)

        case .galleryFrame:
            return renderGalleryFrame(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .editorialCover:
            return renderEditorialCover(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .colorSwatch:
            return renderColorSwatch(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .analog35mm, .analog120, .halfFrame, .contactSheet:
            return BentoAnalogFilmRenderer.render(
                style: config.style,
                images: images,
                photos: renderContext.photos,
                config: config,
                maxDimension: maxDimension,
                saliencyById: renderContext.saliencyById,
                cropRectProvider: { src, dst, focus, crop in
                    aspectFillCropRect(imageSize: src, targetSize: dst, focusPoint: focus, crop: crop)
                }
            )

        case .cinemaStrip:
            return renderCinemaStrip(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .lookbook:
            return renderLookbook(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .overlayCard:
            return renderOverlayCard(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .scrapbook:
            return renderScrapbook(images: images, config: config, maxDimension: maxDimension, context: renderContext)

        case .carousel:
            let slideH = min(renderContext.isPreview ? 580 : 1350, maxDimension * 0.72)
            if renderContext.isPreview {
                return BentoCarouselRenderer.renderPreviewStripWithGuides(
                    images: images,
                    photos: renderContext.photos,
                    config: config,
                    slideMaxHeight: slideH,
                    saliencyById: renderContext.saliencyById,
                    adaptivePalette: renderContext.adaptivePalette,
                    adaptiveDarkPalette: renderContext.adaptiveDarkPalette,
                    mapSnapshot: renderContext.mapSnapshot,
                    cropRectProvider: { src, dst, focus, crop in
                        aspectFillCropRect(imageSize: src, targetSize: dst, focusPoint: focus, crop: crop)
                    }
                )
            } else if let master = BentoCarouselRenderer.renderMasterCanvas(
                images: images,
                photos: renderContext.photos,
                config: config,
                slideMaxHeight: slideH,
                saliencyById: renderContext.saliencyById,
                adaptivePalette: renderContext.adaptivePalette,
                adaptiveDarkPalette: renderContext.adaptiveDarkPalette,
                mapSnapshot: renderContext.mapSnapshot,
                cropRectProvider: { src, dst, focus, crop in
                    aspectFillCropRect(imageSize: src, targetSize: dst, focusPoint: focus, crop: crop)
                }
            ) {
                return (master.image, master.layout)
            }
            return nil
        }
    }

    static func renderCGImage(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat = 2048,
        renderContext: BentoRenderContext = .empty
    ) -> CGImage? {
        renderWithLayout(images: images, config: config, maxDimension: maxDimension, renderContext: renderContext)?.image
    }

    static func renderCGImage(
        images: [CGImage?],
        config: BentoCollageConfig,
        layout: BentoLayoutResult,
        renderContext: BentoRenderContext = .empty
    ) -> CGImage? {
        renderBentoGrid(images: images, config: config, layout: layout, context: renderContext)
    }

    // MARK: - Stil 1: Klassisches Bento Grid (inkl. Adaptive Theme & Map-Kachel)

    private static func renderBentoGrid(
        images: [CGImage?],
        config: BentoCollageConfig,
        layout: BentoLayoutResult,
        context renderContext: BentoRenderContext
    ) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: layout.canvasSize, colorSpace: colorSpace) else { return nil }

        let theme = config.theme
        let palette = theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)
        let minDim = min(layout.canvasSize.width, layout.canvasSize.height)
        let cornerRadius = max(2, round(minDim * theme.tileCornerRadiusRatio))

        // 1. Hintergrund
        let canvasRect = CGRect(origin: .zero, size: layout.canvasSize)
        ctx.setFillColor(cgColor(palette.background, in: colorSpace))
        ctx.fill(canvasRect)
        BentoTextureLibrary.drawThemeBackdropTexture(for: theme, in: ctx, rect: canvasRect)

        // 2. Foto-Kacheln
        for (idx, slotRect) in layout.slotRects.enumerated() {
            let image = idx < images.count ? images[idx] : nil
            let photo = idx < renderContext.photos.count ? renderContext.photos[idx] : nil
            let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
            let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

            drawTile(
                image: image,
                in: slotRect,
                cornerRadius: cornerRadius,
                theme: theme,
                palette: palette,
                minDim: minDim,
                saliency: saliency,
                crop: crop,
                colorSpace: colorSpace,
                context: ctx
            )
        }

        // 3. Optionale Reisekarte in der Map-Kachel
        if let mapRect = layout.mapTileRect {
            drawMapTile(
                snapshot: renderContext.mapSnapshot,
                photos: renderContext.photos,
                in: mapRect,
                cornerRadius: cornerRadius,
                palette: palette,
                theme: theme,
                minDim: minDim,
                colorSpace: colorSpace,
                ctx: ctx
            )
        }

        // 4. Header (Titel, Ort, Datum)
        if let headerRect = layout.headerRect, config.metadata.hasVisibleHeader {
            drawHeader(
                metadata: config.metadata,
                in: headerRect,
                theme: theme,
                palette: palette,
                canvasSize: layout.canvasSize,
                colorSpace: colorSpace,
                context: ctx
            )
        }

        return ctx.makeImage()
    }

    // MARK: - Stil 2: EXIF Gallery Frame (Minimal / Darkroom / Ambient Blur)

    private static func renderGalleryFrame(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 3) + 3) % 3
        let isAmbientBlur = (variant == 2)
        let isDarkroom = (variant == 1)

        let minDim = min(canvasSize.width, canvasSize.height)
        let photo = renderContext.photos.first
        let image = images.first ?? nil

        let bgRGB: BentoRGB
        let titleRGB: BentoRGB
        let metaRGB: BentoRGB
        let accentRGB: BentoRGB

        if isDarkroom {
            bgRGB = BentoRGB(r: 0.063, g: 0.067, b: 0.078)
            titleRGB = BentoRGB(r: 0.953, g: 0.949, b: 0.933)
            metaRGB = BentoRGB(r: 0.68, g: 0.69, b: 0.72)
            accentRGB = BentoRGB(r: 0.92, g: 0.76, b: 0.45)
        } else if isAmbientBlur {
            bgRGB = BentoRGB(r: 0.10, g: 0.10, b: 0.11)
            titleRGB = BentoRGB(r: 0.97, g: 0.96, b: 0.94)
            metaRGB = BentoRGB(r: 0.80, g: 0.79, b: 0.77)
            accentRGB = BentoRGB(r: 0.95, g: 0.95, b: 0.95)
        } else {
            let p = config.theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)
            bgRGB = p.background
            titleRGB = p.title
            metaRGB = p.meta
            accentRGB = p.accent
        }

        // 1. Hintergrund (oder Ambient-Blur des eigenen Fotos)
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(bgRGB, in: colorSpace))
        ctx.fill(canvasRect)

        if isAmbientBlur, let image, let blurred = makeAmbientBackdrop(image: image, targetSize: canvasSize) {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: canvasSize.height)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(blurred, in: canvasRect)
            ctx.restoreGState()
            // Ruhige Abdunklung für satten Galerie-Kontrast
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.04, 0.04, 0.05, 0.42])!)
            ctx.fill(canvasRect)
            BentoTextureLibrary.drawTexture(.filmDust, in: ctx, rect: canvasRect, blendMode: .screen, alpha: 0.12)
        } else {
            BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: canvasRect)
        }

        let pad = round(minDim * 0.082 * config.spacing.paddingMultiplier)
        let hasFooterText = config.metadata.hasVisibleHeader || (config.metadata.showExif && (!(photo?.formattedCameraLine.isEmpty ?? true) || !(photo?.formattedExposureLine.isEmpty ?? true)))
        let footerH = hasFooterText ? round(minDim * 0.145) : 0
        let frameAvail = CGRect(
            x: pad,
            y: pad,
            width: max(40, canvasSize.width - 2 * pad),
            height: max(40, canvasSize.height - 2 * pad - footerH)
        )

        // Foto-Proportion im Passepartout bewahren (statt hartem Quadrat-Zwang!)
        let imgAspect = image.map { CGFloat($0.width) / max(1, CGFloat($0.height)) } ?? photo?.aspectRatio ?? 1.33
        let photoRect = fittedRect(in: frameAvail, aspect: imgAspect)

        // Passepartout-Schatten
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: round(minDim * 0.012)),
            blur: round(minDim * 0.032),
            color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, isDarkroom || isAmbientBlur ? 0.46 : 0.16])!
        )
        ctx.setFillColor(cgColor(bgRGB, in: colorSpace))
        ctx.fill(photoRect)
        ctx.restoreGState()

        if isAmbientBlur {
            // Feiner weißer Museumsrahmen um das schwebende Bild
            let matBorder = max(4, round(minDim * 0.014))
            let matRect = photoRect.insetBy(dx: -matBorder, dy: -matBorder)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.975, 0.970, 0.960, 1.0])!)
            ctx.fill(matRect)
        }

        let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
        let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
        drawClippedImage(image: image, in: photoRect, cornerRadius: isAmbientBlur ? 1 : 3, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

        if isDarkroom {
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 0.16])!)
            ctx.setLineWidth(1.0)
            ctx.stroke(photoRect.insetBy(dx: 0.5, dy: 0.5))
            ctx.restoreGState()
        }

        // EXIF- & Galerie-Fußzeile (links Titel/Kamera, rechts Blende/Zeit/ISO/Koordinaten)
        var headerRect: CGRect? = nil
        if hasFooterText {
            let hr = CGRect(x: pad, y: frameAvail.maxY + round(minDim * 0.028), width: frameAvail.width, height: max(32, footerH - round(minDim * 0.028)))
            headerRect = hr

            let leftTop = config.metadata.effectiveTitle.isEmpty
                ? (config.metadata.showExif ? (photo?.formattedCameraLine ?? "") : "")
                : config.metadata.effectiveTitle
            let leftBottomParts = [
                config.metadata.effectiveTitle.isEmpty ? "" : (config.metadata.showExif ? (photo?.formattedCameraLine ?? "") : ""),
                config.metadata.effectiveMetaLine
            ].filter { !$0.isEmpty }
            let leftBottom = leftBottomParts.joined(separator: "  ·  ")

            let rightTop = config.metadata.showExif ? (photo?.formattedExposureLine ?? "") : ""
            let rightBottom = config.metadata.showExif ? (photo?.formattedCoordinates ?? "") : ""

            let tColor = cgColor(titleRGB, in: colorSpace)
            let mColor = cgColor(metaRGB, in: colorSpace)
            let aColor = cgColor(accentRGB, in: colorSpace)

            let lineFont = CTFontCreateWithName("Georgia-Bold" as CFString, max(13, round(minDim * 0.026)), nil)
            let subFont = CTFontCreateWithName("Menlo-Regular" as CFString, max(9, round(minDim * 0.013)), nil)

            // Feine Trennlinie über dem EXIF-Block
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [metaRGB.r, metaRGB.g, metaRGB.b, 0.28])!)
            ctx.setLineWidth(1.0)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: hr.minX, y: hr.minY))
            ctx.addLine(to: CGPoint(x: hr.maxX, y: hr.minY))
            ctx.strokePath()
            ctx.restoreGState()

            let row1Y = hr.minY + round(minDim * 0.022) + CTFontGetAscent(lineFont)
            let row2Y = row1Y + round(minDim * 0.032)

            if !leftTop.isEmpty {
                drawTextLine(makeLine(text: leftTop, font: lineFont, color: tColor), at: CGPoint(x: hr.minX, y: row1Y), in: ctx)
            }
            if !leftBottom.isEmpty {
                drawTextLine(makeLine(text: leftBottom, font: subFont, color: mColor), at: CGPoint(x: hr.minX, y: row2Y), in: ctx)
            }
            if !rightTop.isEmpty {
                let rLine = makeLine(text: rightTop, font: subFont, color: aColor)
                let rw = CGFloat(CTLineGetTypographicBounds(rLine, nil, nil, nil))
                drawTextLine(rLine, at: CGPoint(x: max(hr.midX, hr.maxX - rw), y: row1Y), in: ctx)
            }
            if !rightBottom.isEmpty {
                let rLine2 = makeLine(text: rightBottom, font: subFont, color: mColor)
                let rw2 = CGFloat(CTLineGetTypographicBounds(rLine2, nil, nil, nil))
                drawTextLine(rLine2, at: CGPoint(x: max(hr.midX, hr.maxX - rw2), y: row2Y), in: ctx)
            }
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: photoRect,
            headerRect: headerRect,
            slotRects: [photoRect],
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - Stil 3: Editorial Magazin-Cover (Classic Serif / Swiss Modern / Split / Poster)

    private static func renderEditorialCover(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 4) + 4) % 4
        let minDim = min(canvasSize.width, canvasSize.height)
        let fullRect = CGRect(origin: .zero, size: canvasSize)

        let photo = renderContext.photos.first
        let image = images.first ?? nil
        let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
        let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
        let palette = config.theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)
        let pad = round(minDim * 0.064)
        let titleText = (config.metadata.effectiveTitle.isEmpty ? "JOURNAL" : config.metadata.effectiveTitle).uppercased()
        let metaLine = config.metadata.effectiveMetaLine.uppercased()
        let subtitle = config.metadata.effectiveSubtitle

        let slotRect: CGRect

        switch variant {
        case 2: // Split Editorial (oben Foto ~72%, unten fester Typo-Block im Kinfolk-Look)
            ctx.setFillColor(cgColor(palette.background, in: colorSpace))
            ctx.fill(fullRect)
            BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: fullRect)

            let splitPad = round(minDim * 0.044 * config.spacing.paddingMultiplier)
            let typoH = round(canvasSize.height * 0.25)
            let photoArea = CGRect(
                x: splitPad,
                y: splitPad,
                width: canvasSize.width - 2 * splitPad,
                height: max(60, canvasSize.height - 2 * splitPad - typoH)
            )
            slotRect = photoArea
            let cornerR = max(2, round(minDim * config.theme.tileCornerRadiusRatio))
            drawClippedImage(image: image, in: photoArea, cornerRadius: cornerR, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            let textTop = photoArea.maxY + round(minDim * 0.032)
            // Akzent-Regel über Typo-Block
            ctx.setFillColor(cgColor(palette.accent, in: colorSpace))
            ctx.fill(CGRect(x: splitPad, y: photoArea.maxY + round(minDim * 0.016), width: round(minDim * 0.09), height: max(2, round(minDim * 0.004))))

            let hFont = fittedFont(name: config.theme.titleFontName, text: config.metadata.effectiveTitle.isEmpty ? "Journal" : config.metadata.effectiveTitle, preferredSize: round(minDim * 0.064), minSize: 18, maxWidth: photoArea.width)
            let hLine = makeLine(text: config.metadata.effectiveTitle.isEmpty ? "Journal" : config.metadata.effectiveTitle, font: hFont, color: cgColor(palette.title, in: colorSpace))
            let baseline1 = textTop + round(minDim * 0.018) + CTFontGetAscent(hFont)
            drawTextLine(hLine, at: CGPoint(x: splitPad, y: baseline1), in: ctx)

            let bottomParts = [subtitle, metaLine].filter { !$0.isEmpty }.joined(separator: "  ·  ")
            if !bottomParts.isEmpty {
                let mFont = fittedFont(name: config.theme.metaFontName, text: bottomParts, preferredSize: round(minDim * 0.022), minSize: 10, maxWidth: photoArea.width)
                drawTextLine(makeLine(text: bottomParts, font: mFont, color: cgColor(palette.meta, in: colorSpace)), at: CGPoint(x: splitPad, y: canvasSize.height - splitPad), in: ctx)
            }

        case 3: // Poster Rahmen (Passepartout-Rand + vertikale Seiten-Signatur + Bold Title unten)
            let frameBg = config.theme.isDark ? palette.background : BentoRGB(r: 0.972, g: 0.964, b: 0.946)
            ctx.setFillColor(cgColor(frameBg, in: colorSpace))
            ctx.fill(fullRect)
            BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: fullRect)

            let borderInset = round(minDim * 0.056)
            let sideBand = round(minDim * 0.068)
            let posterRect = CGRect(
                x: sideBand,
                y: borderInset,
                width: max(60, canvasSize.width - sideBand - borderInset),
                height: max(60, canvasSize.height - borderInset * 2.15)
            )
            slotRect = posterRect
            drawClippedImage(image: image, in: posterRect, cornerRadius: 2, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            // Vertikaler Ort-/Datum-Streifen links außerhalb des Bildes
            let vertText = metaLine.isEmpty ? "POCKET EDITION" : metaLine
            let vertFont = CTFontCreateWithName("Menlo-Regular" as CFString, max(9, round(minDim * 0.015)), nil)
            let vertLine = makeLine(text: vertText, font: vertFont, color: cgColor(palette.meta, in: colorSpace))
            ctx.saveGState()
            ctx.translateBy(x: sideBand * 0.62, y: posterRect.maxY)
            ctx.rotate(by: -.pi / 2)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.textPosition = .zero
            CTLineDraw(vertLine, ctx)
            ctx.restoreGState()

            // Große Titelzeile unten unter dem Foto
            let posterTitle = config.metadata.effectiveTitle.isEmpty ? "ARCHIVE EDITION" : titleText
            let pFont = fittedFont(name: "HelveticaNeue-Bold", text: posterTitle, preferredSize: round(minDim * 0.052), minSize: 16, maxWidth: posterRect.width)
            drawTextLine(makeLine(text: posterTitle, font: pFont, color: cgColor(palette.title, in: colorSpace)), at: CGPoint(x: posterRect.minX, y: posterRect.maxY + round(minDim * 0.024) + CTFontGetAscent(pFont)), in: ctx)

        default: // 0: Classic Serif (zentriert), 1: Swiss Modern (linksbündig + Akzentbalken + Ausgabe rechts)
            let isSwiss = (variant == 1)
            slotRect = fullRect

            drawClippedImage(image: image, in: fullRect, cornerRadius: 0, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            if let topGrad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(colorSpace: colorSpace, components: [0, 0, 0, isSwiss ? 0.56 : 0.52])!,
                    CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0])!
                ] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.saveGState()
                ctx.drawLinearGradient(topGrad, start: .zero, end: CGPoint(x: 0, y: canvasSize.height * 0.40), options: [])
                ctx.restoreGState()
            }
            if let botGrad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0])!,
                    CGColor(colorSpace: colorSpace, components: [0, 0, 0, isSwiss ? 0.52 : 0.36])!
                ] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.saveGState()
                ctx.drawLinearGradient(botGrad, start: CGPoint(x: 0, y: canvasSize.height * 0.62), end: CGPoint(x: 0, y: canvasSize.height), options: [])
                ctx.restoreGState()
            }

            let white = CGColor(colorSpace: colorSpace, components: [0.985, 0.976, 0.955, 0.96])!
            let accentCG = cgColor(palette.accent, in: colorSpace)

            let headlineFont = fittedFont(
                name: isSwiss ? "HelveticaNeue-Bold" : "Georgia-Bold",
                text: titleText,
                preferredSize: round(minDim * (isSwiss ? 0.118 : 0.135)),
                minSize: 26,
                maxWidth: canvasSize.width - 2 * pad - (isSwiss ? round(minDim * 0.14) : 0)
            )
            let headlineY = pad + round(minDim * 0.036) + CTFontGetAscent(headlineFont)
            let headline = makeLine(text: titleText, font: headlineFont, color: white)
            let hBounds = CTLineGetBoundsWithOptions(headline, .useOpticalBounds)

            if isSwiss {
                ctx.setFillColor(accentCG)
                ctx.fill(CGRect(x: pad, y: pad * 0.68, width: round(minDim * 0.10), height: max(3, round(minDim * 0.006))))
                drawTextLine(headline, at: CGPoint(x: pad, y: headlineY), in: ctx)

                let issueFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(12, round(minDim * 0.022)), nil)
                let issueTag = makeLine(text: "026", font: issueFont, color: accentCG)
                let iw = CGFloat(CTLineGetTypographicBounds(issueTag, nil, nil, nil))
                drawTextLine(issueTag, at: CGPoint(x: canvasSize.width - pad - iw, y: pad * 0.72 + CTFontGetAscent(issueFont)), in: ctx)
            } else {
                let hx = (canvasSize.width - hBounds.width) / 2.0
                drawTextLine(headline, at: CGPoint(x: max(pad, hx), y: headlineY), in: ctx)
            }

            // Depth-Typography: Vordergrund-Motiv mithilfe der Vision-Instanzmaske über die Headline blenden!
            if config.metadata.showDepthTitle,
               let image,
               let mask = renderContext.heroForegroundMask {
                drawForegroundCutout(image: image, mask: mask, in: fullRect, saliency: saliency, crop: crop, ctx: ctx)
            }

            let issueFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(10, round(minDim * 0.018)), nil)
            if !metaLine.isEmpty {
                let text = isSwiss ? metaLine : "NO. 26  ·  \(metaLine)"
                let line = makeLine(text: text, font: issueFont, color: isSwiss ? white : accentCG)
                let iw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                let x = isSwiss ? pad : max(pad, (canvasSize.width - iw) / 2.0)
                let y = isSwiss ? (canvasSize.height - pad * 1.15) : (pad * 0.72 + CTFontGetAscent(issueFont))
                drawTextLine(line, at: CGPoint(x: x, y: y), in: ctx)
            }
            if !subtitle.isEmpty {
                let subFont = CTFontCreateWithName(isSwiss ? "HelveticaNeue-Medium" as CFString : "Georgia-Italic" as CFString, max(12, round(minDim * 0.028)), nil)
                let subLine = makeLine(text: subtitle, font: subFont, color: white)
                let sw = CGFloat(CTLineGetTypographicBounds(subLine, nil, nil, nil))
                let x = isSwiss ? pad : max(pad, (canvasSize.width - sw) / 2.0)
                drawTextLine(subLine, at: CGPoint(x: x, y: canvasSize.height - pad * 0.62), in: ctx)
            }
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: slotRect,
            headerRect: nil,
            slotRects: [slotRect],
            variantCount: 4,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - Stil 4: Color Swatch / Pantone-Farbpalette (Streifen / Dots / Pantone-Karte / Seitenleiste)

    private static func renderColorSwatch(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 4) + 4) % 4
        let minDim = min(canvasSize.width, canvasSize.height)
        let palette = config.theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)

        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(palette.background, in: colorSpace))
        ctx.fill(canvasRect)
        BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: canvasRect)

        let pad = round(minDim * 0.058 * config.spacing.paddingMultiplier)
        let innerW = canvasSize.width - 2 * pad
        let photo = renderContext.photos.first
        let image = images.first ?? nil
        let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
        let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
        let cornerR = max(3, round(minDim * config.theme.tileCornerRadiusRatio))

        let swatches: [BentoRGB]
        if !renderContext.dominantColors.isEmpty {
            swatches = Array(renderContext.dominantColors.prefix(5))
        } else if let image {
            swatches = BentoVisualAnalyzer.extractPalette(from: image, count: 5)
        } else {
            swatches = [palette.title, palette.accent, palette.meta, palette.background]
        }

        let hexFont = CTFontCreateWithName("Menlo-Regular" as CFString, max(8.5, round(minDim * 0.013)), nil)
        let metaColor = cgColor(palette.meta, in: colorSpace)
        let photoRect: CGRect

        switch variant {
        case 2: // Pantone-Karte (weißes Gallery-Card-Konzept mit starkem Hauptfarbfeld + 4 Begleitchips)
            let cardMargin = round(minDim * 0.06)
            let cardRect = CGRect(x: cardMargin, y: cardMargin, width: canvasSize.width - 2 * cardMargin, height: canvasSize.height - 2 * cardMargin)
            let cardR = max(6, cornerR * 1.4)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: round(minDim * 0.012)), blur: round(minDim * 0.028), color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, config.theme.isDark ? 0.45 : 0.14])!)
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.992, 0.990, 0.985, 1.0])!)
            ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: cardR, cornerHeight: cardR, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

            let innerPad = round(cardRect.width * 0.055)
            let pRect = CGRect(x: cardRect.minX + innerPad, y: cardRect.minY + innerPad, width: cardRect.width - 2 * innerPad, height: cardRect.height * 0.62)
            photoRect = pRect
            drawClippedImage(image: image, in: pRect, cornerRadius: max(2, cornerR * 0.6), saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            let barY = pRect.maxY + round(innerPad * 0.75)
            let primarySwatch = swatches.last ?? palette.accent
            let accentBand = CGRect(x: pRect.minX, y: barY, width: pRect.width * 0.46, height: cardRect.maxY - innerPad - barY)
            ctx.setFillColor(cgColor(primarySwatch, in: colorSpace))
            ctx.addPath(CGPath(roundedRect: accentBand, cornerWidth: 4, cornerHeight: 4, transform: nil))
            ctx.fillPath()

            let inkDark = CGColor(colorSpace: colorSpace, components: [0.10, 0.10, 0.11, 1.0])!
            let inkSub = CGColor(colorSpace: colorSpace, components: [0.42, 0.42, 0.45, 1.0])!
            let codeFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(13, round(minDim * 0.028)), nil)
            let hex = BentoVisualAnalyzer.hexString(for: primarySwatch)
            let rightX = accentBand.maxX + innerPad * 0.75
            drawTextLine(makeLine(text: "SWATCH  \(hex)", font: codeFont, color: inkDark), at: CGPoint(x: rightX, y: barY + CTFontGetAscent(codeFont)), in: ctx)

            let labelText = config.metadata.effectiveTitle.isEmpty ? config.metadata.effectiveMetaLine : config.metadata.effectiveTitle
            if !labelText.isEmpty {
                let lFont = CTFontCreateWithName("HelveticaNeue" as CFString, max(10, round(minDim * 0.017)), nil)
                drawTextLine(makeLine(text: labelText, font: lFont, color: inkSub), at: CGPoint(x: rightX, y: barY + round(minDim * 0.056)), in: ctx)
            }

            let dotSize = max(14, round(minDim * 0.036))
            let dotGap = max(6, round(dotSize * 0.35))
            for (idx, c) in swatches.prefix(5).enumerated() {
                let dx = rightX + CGFloat(idx) * (dotSize + dotGap)
                if dx + dotSize <= pRect.maxX {
                    ctx.setFillColor(cgColor(c, in: colorSpace))
                    ctx.fillEllipse(in: CGRect(x: dx, y: accentBand.maxY - dotSize, width: dotSize, height: dotSize))
                }
            }

        case 3: // Vertikale Swatch-Seitenleiste rechts neben dem Foto
            let sideColW = round(innerW * 0.22)
            let gap = round(minDim * 0.024)
            let footerH: CGFloat = (config.metadata.hasVisibleHeader) ? round(minDim * 0.09) : 0
            let mainH = max(60, canvasSize.height - 2 * pad - footerH)
            let pRect = CGRect(x: pad, y: pad, width: max(60, innerW - sideColW - gap), height: mainH)
            photoRect = pRect
            drawClippedImage(image: image, in: pRect, cornerRadius: cornerR, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            let count = max(1, swatches.count)
            let sGap = round(minDim * 0.014)
            let blockH = (mainH - CGFloat(count - 1) * sGap) / CGFloat(count)
            let colX = pRect.maxX + gap
            for (idx, color) in swatches.enumerated() {
                let by = pad + CGFloat(idx) * (blockH + sGap)
                let rect = CGRect(x: colX, y: by, width: sideColW, height: blockH)
                ctx.saveGState()
                ctx.setFillColor(cgColor(color, in: colorSpace))
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: max(3, cornerR * 0.6), cornerHeight: max(3, cornerR * 0.6), transform: nil))
                ctx.fillPath()
                ctx.restoreGState()

                let hex = BentoVisualAnalyzer.hexString(for: color)
                let labelColor = colorLuminance(color) < 0.45
                    ? CGColor(colorSpace: colorSpace, components: [0.97, 0.97, 0.97, 0.92])!
                    : CGColor(colorSpace: colorSpace, components: [0.10, 0.10, 0.11, 0.88])!
                drawTextLine(makeLine(text: hex, font: hexFont, color: labelColor), at: CGPoint(x: rect.minX + 8, y: rect.maxY - 10), in: ctx)
            }

            if footerH > 0 {
                let footerY = pRect.maxY + round(minDim * 0.056)
                if !config.metadata.effectiveTitle.isEmpty {
                    let tFont = CTFontCreateWithName(config.theme.titleFontName as CFString, max(13, round(minDim * 0.026)), nil)
                    drawTextLine(makeLine(text: config.metadata.effectiveTitle, font: tFont, color: cgColor(palette.title, in: colorSpace)), at: CGPoint(x: pad, y: footerY), in: ctx)
                }
                if !config.metadata.effectiveMetaLine.isEmpty {
                    let mFont = CTFontCreateWithName(config.theme.metaFontName as CFString, max(10, round(minDim * 0.015)), nil)
                    let mLine = makeLine(text: config.metadata.effectiveMetaLine, font: mFont, color: metaColor)
                    let mw = CGFloat(CTLineGetTypographicBounds(mLine, nil, nil, nil))
                    drawTextLine(mLine, at: CGPoint(x: max(pad, canvasSize.width - pad - mw), y: footerY), in: ctx)
                }
            }

        default: // 0: Streifen Unten, 1: Dots Unten
            let swatchSectionH = round(canvasSize.height * 0.22)
            let pRect = CGRect(
                x: pad,
                y: pad,
                width: innerW,
                height: max(60, canvasSize.height - 2 * pad - swatchSectionH)
            )
            photoRect = pRect
            drawClippedImage(image: image, in: pRect, cornerRadius: cornerR, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            let stripY = pRect.maxY + round(minDim * 0.028)
            let chipGap = round(minDim * 0.016)
            let chipCount = max(1, swatches.count)
            let chipW = (innerW - CGFloat(chipCount - 1) * chipGap) / CGFloat(chipCount)
            let chipH = round(swatchSectionH * (variant == 0 ? 0.50 : 0.42))

            for (idx, color) in swatches.enumerated() {
                let cx = pad + CGFloat(idx) * (chipW + chipGap)
                let chipRect = CGRect(x: cx, y: stripY, width: chipW, height: chipH)

                if variant == 1 {
                    let d = min(chipW, chipH)
                    let circleRect = CGRect(x: chipRect.midX - d / 2, y: chipRect.minY, width: d, height: d)
                    ctx.setFillColor(cgColor(color, in: colorSpace))
                    ctx.fillEllipse(in: circleRect)
                } else {
                    let chipPath = CGPath(roundedRect: chipRect, cornerWidth: max(3, cornerR * 0.6), cornerHeight: max(3, cornerR * 0.6), transform: nil)
                    ctx.saveGState()
                    ctx.setFillColor(cgColor(color, in: colorSpace))
                    ctx.addPath(chipPath)
                    ctx.fillPath()
                    ctx.restoreGState()
                }

                let hex = BentoVisualAnalyzer.hexString(for: color)
                let line = makeLine(text: hex, font: hexFont, color: metaColor)
                drawTextLine(line, at: CGPoint(x: cx, y: stripY + chipH + round(minDim * 0.022)), in: ctx)
            }

            let footerY = stripY + chipH + round(minDim * 0.062)
            let title = config.metadata.effectiveTitle
            let meta = config.metadata.effectiveMetaLine
            if !title.isEmpty {
                let titleFont = CTFontCreateWithName(config.theme.titleFontName as CFString, max(13, round(minDim * 0.026)), nil)
                drawTextLine(makeLine(text: title, font: titleFont, color: cgColor(palette.title, in: colorSpace)), at: CGPoint(x: pad, y: footerY), in: ctx)
            }
            if !meta.isEmpty {
                let metaFont = CTFontCreateWithName(config.theme.metaFontName as CFString, max(10, round(minDim * 0.015)), nil)
                let mLine = makeLine(text: meta, font: metaFont, color: metaColor)
                let mw = CGFloat(CTLineGetTypographicBounds(mLine, nil, nil, nil))
                drawTextLine(mLine, at: CGPoint(x: max(pad, canvasSize.width - pad - mw), y: footerY), in: ctx)
            }
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: photoRect,
            headerRect: nil,
            slotRects: [photoRect],
            variantCount: 4,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - Stil 5: Kino-Storyboard (Cinemascope / Storyboard-Bogen / 2×2 Sequenz)

    private static func renderCinemaStrip(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 3) + 3) % 3
        let isStoryboard = (variant == 1)
        let isQuadGrid = (variant == 2)
        let minDim = min(canvasSize.width, canvasSize.height)

        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        let bg = isStoryboard
            ? BentoRGB(r: 0.953, g: 0.941, b: 0.914) // Warmes Storyboard-Papier #F3F0E9
            : BentoRGB(r: 0.039, g: 0.043, b: 0.055)
        ctx.setFillColor(cgColor(bg, in: colorSpace))
        ctx.fill(canvasRect)
        if isStoryboard {
            BentoTextureLibrary.drawTexture(.cottonPaper, in: ctx, rect: canvasRect, blendMode: .multiply, alpha: 0.16)
        } else {
            BentoTextureLibrary.drawTexture(.filmDust, in: ctx, rect: canvasRect, blendMode: .screen, alpha: 0.10)
        }

        let pad = round(minDim * 0.055)
        let gap = round(minDim * 0.026)
        let availW = canvasSize.width - 2 * pad
        let headerH: CGFloat = config.metadata.hasVisibleHeader ? round(minDim * 0.095) : 0
        let availH = canvasSize.height - 2 * pad - headerH

        var slotRects: [CGRect] = []
        var gridBox: CGRect = .zero

        if isQuadGrid {
            let count = min(4, max(2, images.count))
            let cols = 2
            let rows = Int(ceil(Double(count) / 2.0))
            let cellW = (availW - gap) / 2.0
            let targetAspect: CGFloat = 1.78
            let maxCellH = (availH - CGFloat(max(0, rows - 1)) * gap) / CGFloat(rows)
            let cellH = min(cellW / targetAspect, maxCellH)
            let actualW = min(cellW, cellH * targetAspect)
            let totalW = actualW * CGFloat(cols) + gap
            let totalH = cellH * CGFloat(rows) + CGFloat(max(0, rows - 1)) * gap
            let sx = (canvasSize.width - totalW) / 2.0
            let sy = pad + max(0, (availH - totalH) / 2.0)
            gridBox = CGRect(x: sx, y: sy, width: totalW, height: totalH)

            for idx in 0..<count {
                let r = idx / 2
                let c = idx % 2
                let rect = CGRect(
                    x: sx + CGFloat(c) * (actualW + gap),
                    y: sy + CGFloat(r) * (cellH + gap),
                    width: actualW,
                    height: cellH
                )
                slotRects.append(rect)
                let photo = idx < renderContext.photos.count ? renderContext.photos[idx] : nil
                let image = idx < images.count ? images[idx] : nil
                let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
                let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
                drawClippedImage(image: image, in: rect, cornerRadius: 2, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)
                ctx.saveGState()
                ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 0.16])!)
                ctx.setLineWidth(1.0)
                ctx.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
                ctx.restoreGState()
            }
        } else {
            let frameCount = min(3, max(2, images.count))
            let cinemaAspect: CGFloat = isStoryboard ? 1.85 : 2.39
            let idealFrameH = availW / cinemaAspect
            let maxFrameH = (availH - CGFloat(frameCount - 1) * (gap + (isStoryboard ? round(minDim * 0.022) : 0))) / CGFloat(frameCount)
            let frameH = min(idealFrameH, maxFrameH)
            let frameW = min(availW, frameH * cinemaAspect)
            let rowStep = frameH + gap + (isStoryboard ? round(minDim * 0.022) : 0)
            let totalH = CGFloat(frameCount) * frameH + CGFloat(frameCount - 1) * (rowStep - frameH)
            let startY = pad + (headerH > 0 ? headerH * 0.35 : 0) + max(0, (availH - totalH) / 2.0)
            let startX = (canvasSize.width - frameW) / 2.0
            gridBox = CGRect(x: startX, y: startY, width: frameW, height: totalH)

            let scFont = CTFontCreateWithName("Menlo-Regular" as CFString, max(8.5, round(minDim * 0.013)), nil)
            let inkColor = CGColor(colorSpace: colorSpace, components: [0.16, 0.15, 0.14, 0.72])!

            for idx in 0..<frameCount {
                let rect = CGRect(x: startX, y: startY + CGFloat(idx) * rowStep, width: frameW, height: frameH)
                slotRects.append(rect)

                let photo = idx < renderContext.photos.count ? renderContext.photos[idx] : nil
                let image = idx < images.count ? images[idx] : nil
                let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
                let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

                drawClippedImage(image: image, in: rect, cornerRadius: isStoryboard ? 3 : 2, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)
                ctx.saveGState()
                ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: isStoryboard ? [0.1, 0.1, 0.1, 0.28] : [1, 1, 1, 0.14])!)
                ctx.setLineWidth(1.0)
                ctx.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
                ctx.restoreGState()

                if isStoryboard {
                    let scLabel = String(format: "SC. %02d   ·   00:0%d:12", idx + 1, (idx + 1) * 4)
                    drawTextLine(makeLine(text: scLabel, font: scFont, color: inkColor), at: CGPoint(x: rect.minX, y: rect.maxY + round(minDim * 0.020)), in: ctx)
                }
            }
        }

        // Filmischer Untertitel / Storyboard-Titel unten
        if let subtitleText = [!config.metadata.effectiveSubtitle.isEmpty ? config.metadata.effectiveSubtitle : nil,
                               !config.metadata.effectiveTitle.isEmpty ? config.metadata.effectiveTitle : nil,
                               !config.metadata.effectiveMetaLine.isEmpty ? config.metadata.effectiveMetaLine : nil]
            .compactMap({ $0 })
            .first {
            let subFont = CTFontCreateWithName(isStoryboard ? "Georgia-Bold" as CFString : "HelveticaNeue-Medium" as CFString, max(12, round(minDim * 0.026)), nil)
            let subColor = isStoryboard
                ? CGColor(colorSpace: colorSpace, components: [0.12, 0.11, 0.10, 0.94])!
                : CGColor(colorSpace: colorSpace, components: [0.965, 0.855, 0.455, 0.94])!
            let line = makeLine(text: subtitleText, font: subFont, color: subColor)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let y = (slotRects.last?.maxY ?? (canvasSize.height - pad)) + round(minDim * (isStoryboard ? 0.056 : 0.044))
            drawTextLine(line, at: CGPoint(x: max(pad, (canvasSize.width - w) / 2.0), y: min(canvasSize.height - pad * 0.4, y)), in: ctx)
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: gridBox,
            headerRect: nil,
            slotRects: slotRects,
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - Neue Stile: Lookbook (Editorial Spread mit Negativraum) & Overlay-Karte (PiP)

    private static func renderLookbook(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 3) + 3) % 3
        let minDim = min(canvasSize.width, canvasSize.height)
        let palette = config.theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)

        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(palette.background, in: colorSpace))
        ctx.fill(canvasRect)
        BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: canvasRect)

        let count = min(5, max(2, max(images.count, renderContext.photos.count)))
        let pad = round(minDim * 0.058 * config.spacing.paddingMultiplier)
        let gap = round(minDim * 0.022 * config.spacing.gapMultiplier)
        let inner = CGRect(x: pad, y: pad, width: canvasSize.width - 2 * pad, height: canvasSize.height - 2 * pad)
        let cornerR = max(2, round(minDim * config.theme.tileCornerRadiusRatio))

        var slotRects: [CGRect] = []
        var typoRect: CGRect = .zero

        switch variant {
        case 1: // Galerie-Spalte: links ruhige Typo + Mini-Foto, rechts vertikale Serie
            let leftW = round(inner.width * 0.36)
            let rightW = max(60, inner.width - leftW - gap)
            typoRect = CGRect(x: inner.minX, y: inner.minY, width: leftW, height: inner.height * 0.44)

            let rightCount = max(1, count - 1)
            let rGap = gap
            let rH = (inner.height - CGFloat(rightCount - 1) * rGap) / CGFloat(rightCount)
            // Hero (Slot 0) steht groß rechts oben!
            let heroRect = CGRect(x: inner.minX + leftW + gap, y: inner.minY, width: rightW, height: rH)
            slotRects.append(heroRect)

            // Slot 1 als kleines Detail-Bild unten links unter der Typo
            let detailH = min(inner.height * 0.40, leftW * 1.15)
            let detailRect = CGRect(x: inner.minX, y: inner.maxY - detailH, width: leftW, height: detailH)
            if count >= 2 {
                slotRects.append(detailRect)
            }
            for idx in 2..<count {
                let rIdx = idx - 1
                let rect = CGRect(x: inner.minX + leftW + gap, y: inner.minY + CGFloat(rIdx) * (rH + rGap), width: rightW, height: rH)
                slotRects.append(rect)
            }

        case 2: // Fokus + Rand: zentriertes großes Hero oben, Typo unten links, Detailstreifen unten rechts
            let heroH = round(inner.height * 0.68)
            let heroInset = round(inner.width * 0.06)
            slotRects.append(CGRect(x: inner.minX + heroInset, y: inner.minY, width: inner.width - 2 * heroInset, height: heroH))

            let botY = inner.minY + heroH + gap * 1.2
            let botH = max(40, inner.maxY - botY)
            typoRect = CGRect(x: inner.minX, y: botY, width: inner.width * 0.44, height: botH)

            let secCount = count - 1
            let stripX = inner.minX + inner.width * 0.48
            let stripW = max(40, inner.maxX - stripX)
            let cellW = (stripW - CGFloat(max(0, secCount - 1)) * gap * 0.7) / CGFloat(max(1, secCount))
            for i in 0..<secCount {
                slotRects.append(CGRect(x: stripX + CGFloat(i) * (cellW + gap * 0.7), y: botY, width: cellW, height: botH))
            }

        default: // 0: Editorial Spread (großer Hero links oben, Luft + Typo rechts oben, Detailreihe unten)
            let topH = round(inner.height * 0.64)
            let heroW = round(inner.width * 0.60)
            slotRects.append(CGRect(x: inner.minX, y: inner.minY, width: heroW, height: topH))

            typoRect = CGRect(x: inner.minX + heroW + gap, y: inner.minY, width: max(40, inner.width - heroW - gap), height: topH)

            let secCount = count - 1
            let botY = inner.minY + topH + gap
            let botH = max(40, inner.maxY - botY)
            let cellW = (inner.width - CGFloat(max(0, secCount - 1)) * gap) / CGFloat(max(1, secCount))
            for i in 0..<secCount {
                slotRects.append(CGRect(x: inner.minX + CGFloat(i) * (cellW + gap), y: botY, width: cellW, height: botH))
            }
        }

        for (idx, rect) in slotRects.enumerated() {
            let photo = idx < renderContext.photos.count ? renderContext.photos[idx] : nil
            let image = idx < images.count ? images[idx] : nil
            let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
            let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
            drawTile(
                image: image,
                in: rect,
                cornerRadius: cornerR,
                theme: config.theme,
                palette: palette,
                minDim: minDim,
                saliency: saliency,
                crop: crop,
                colorSpace: colorSpace,
                context: ctx
            )
        }

        // Typo-Block im Negativraum
        if !typoRect.isEmpty {
            let titleText = config.metadata.effectiveTitle.isEmpty ? "NOTES" : config.metadata.effectiveTitle
            let subtitleText = config.metadata.effectiveSubtitle
            let metaText = config.metadata.effectiveMetaLine
            let cameraText = (config.metadata.showExif ? renderContext.photos.first?.formattedCameraLine : nil) ?? ""

            var cy = typoRect.minY + round(minDim * 0.01)
            ctx.setFillColor(cgColor(palette.accent, in: colorSpace))
            ctx.fill(CGRect(x: typoRect.minX, y: cy, width: min(typoRect.width * 0.45, round(minDim * 0.08)), height: max(2, round(minDim * 0.004))))
            cy += round(minDim * 0.022)

            if config.metadata.showTitle || !config.metadata.effectiveTitle.isEmpty {
                let tFont = fittedFont(name: config.theme.titleFontName, text: titleText, preferredSize: round(minDim * 0.036), minSize: 13, maxWidth: typoRect.width)
                drawTextLine(makeLine(text: titleText, font: tFont, color: cgColor(palette.title, in: colorSpace)), at: CGPoint(x: typoRect.minX, y: cy + CTFontGetAscent(tFont)), in: ctx)
                cy += CTFontGetSize(tFont) * 1.45
            }
            if !subtitleText.isEmpty && cy + 20 < typoRect.maxY {
                let sFont = fittedFont(name: "Georgia-Italic", text: subtitleText, preferredSize: round(minDim * 0.021), minSize: 10, maxWidth: typoRect.width)
                drawTextLine(makeLine(text: subtitleText, font: sFont, color: cgColor(palette.title, in: colorSpace)), at: CGPoint(x: typoRect.minX, y: cy + CTFontGetAscent(sFont)), in: ctx)
                cy += CTFontGetSize(sFont) * 1.5
            }
            let detailLines = [metaText, cameraText].filter { !$0.isEmpty }
            for item in detailLines where cy + 14 < typoRect.maxY {
                let mFont = fittedFont(name: config.theme.metaFontName, text: item, preferredSize: round(minDim * 0.016), minSize: 9, maxWidth: typoRect.width)
                drawTextLine(makeLine(text: item, font: mFont, color: cgColor(palette.meta, in: colorSpace)), at: CGPoint(x: typoRect.minX, y: cy + CTFontGetAscent(mFont)), in: ctx)
                cy += CTFontGetSize(mFont) * 1.5
            }
        }

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: inner,
            headerRect: nil,
            slotRects: slotRects,
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    private static func renderOverlayCard(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 3) + 3) % 3
        let minDim = min(canvasSize.width, canvasSize.height)
        let fullRect = CGRect(origin: .zero, size: canvasSize)
        let palette = config.theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)

        // 1. Vollflächiger Hero-Hintergrund (Slot 0)
        let heroPhoto = renderContext.photos.first
        let heroImg = images.first ?? nil
        let heroCrop = heroPhoto.flatMap { config.slotCrops[$0.id] } ?? .identity
        let heroSal = heroPhoto.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)
        drawClippedImage(image: heroImg, in: fullRect, cornerRadius: 0, saliency: heroSal, crop: heroCrop, colorSpace: colorSpace, ctx: ctx)

        // Sanfte Schutz-Vignette oben & unten für Text + Tiefe
        if let vGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.42])!,
                CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.08])!,
                CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.36])!
            ] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) {
            ctx.saveGState()
            ctx.drawLinearGradient(vGrad, start: .zero, end: CGPoint(x: 0, y: canvasSize.height), options: [])
            ctx.restoreGState()
        }

        let pad = round(minDim * 0.064)
        var slotRects: [CGRect] = [fullRect]
        var slotAngles: [CGFloat] = [0]
        var insetSpecs: [(index: Int, rect: CGRect, angle: CGFloat)] = []

        if variant == 2 && max(images.count, renderContext.photos.count) >= 3 {
            let cw = round(canvasSize.width * 0.36)
            let ch = round(cw * 1.22)
            let r1 = CGRect(x: canvasSize.width - pad - cw * 1.15, y: canvasSize.height - pad - ch * 1.12, width: cw, height: ch)
            let r2 = CGRect(x: canvasSize.width - pad - cw * 0.88, y: canvasSize.height - pad - ch * 0.88, width: cw, height: ch)
            insetSpecs.append((1, r1, -0.045))
            insetSpecs.append((2, r2, 0.032))
            slotRects.append(r1)
            slotRects.append(r2)
            slotAngles.append(-0.045)
            slotAngles.append(0.032)
        } else {
            let cw = round(canvasSize.width * 0.40)
            let ch = round(cw * 1.24)
            let isLeft = (variant == 1)
            let ix = isLeft ? pad : (canvasSize.width - pad - cw)
            let iy = canvasSize.height - pad - ch
            let r = CGRect(x: ix, y: iy, width: cw, height: ch)
            let angle: CGFloat = isLeft ? -0.024 : 0.022
            insetSpecs.append((1, r, angle))
            slotRects.append(r)
            slotAngles.append(angle)
        }

        let frameBorder = max(4, round(minDim * 0.010))
        let insetCorner = max(4, round(minDim * 0.016))

        for spec in insetSpecs {
            let idx = spec.index
            let cardRect = spec.rect
            let photo = idx < renderContext.photos.count ? renderContext.photos[idx] : nil
            let img = idx < images.count ? images[idx] : nil
            let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
            let sal = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

            ctx.saveGState()
            ctx.translateBy(x: cardRect.midX, y: cardRect.midY)
            ctx.rotate(by: spec.angle)
            ctx.translateBy(x: -cardRect.midX, y: -cardRect.midY)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: round(minDim * 0.014)), blur: round(minDim * 0.032), color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.42])!)
            let frameBg = config.theme.isDark
                ? CGColor(colorSpace: colorSpace, components: [0.14, 0.14, 0.16, 1.0])!
                : CGColor(colorSpace: colorSpace, components: [0.985, 0.982, 0.974, 1.0])!
            ctx.setFillColor(frameBg)
            ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: insetCorner, cornerHeight: insetCorner, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

            let innerRect = cardRect.insetBy(dx: frameBorder, dy: frameBorder)
            drawClippedImage(image: img, in: innerRect, cornerRadius: max(2, insetCorner * 0.65), saliency: sal, crop: crop, colorSpace: colorSpace, ctx: ctx)
            ctx.restoreGState()
        }

        // Titel / Ort oben auf freier Fläche
        if config.metadata.hasVisibleHeader {
            let white = CGColor(colorSpace: colorSpace, components: [0.985, 0.980, 0.968, 0.96])!
            let subWhite = CGColor(colorSpace: colorSpace, components: [0.92, 0.91, 0.89, 0.85])!
            let titleText = config.metadata.effectiveTitle
            let metaText = config.metadata.effectiveMetaLine
            var y = pad
            if !titleText.isEmpty {
                let tFont = fittedFont(name: config.theme.titleFontName, text: titleText, preferredSize: round(minDim * 0.044), minSize: 16, maxWidth: canvasSize.width - 2 * pad)
                drawTextLine(makeLine(text: titleText, font: tFont, color: white), at: CGPoint(x: pad, y: y + CTFontGetAscent(tFont)), in: ctx)
                y += CTFontGetSize(tFont) * 1.28
            }
            if !metaText.isEmpty {
                let mFont = fittedFont(name: config.theme.metaFontName, text: metaText, preferredSize: round(minDim * 0.019), minSize: 10, maxWidth: canvasSize.width - 2 * pad)
                drawTextLine(makeLine(text: metaText, font: mFont, color: subWhite), at: CGPoint(x: pad, y: y + CTFontGetAscent(mFont)), in: ctx)
            }
        }

        let hitOrder = Array(insetSpecs.map(\.index).reversed()) + [0]
        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: fullRect,
            headerRect: nil,
            slotRects: slotRects,
            slotAngles: slotAngles,
            hitTestOrder: hitOrder,
            variantCount: 3,
            appliedVariant: variant
        )
        return (out, layout)
    }

    // MARK: - Stil 6: Scrapbook / Polaroid-Tisch (Tisch / Fächer / Kaskade / Pinboard)

    private static func scrapbookRowDistribution(count: Int, gridAspect: CGFloat) -> [Int] {
        if gridAspect < 0.72 {
            // Schlankes Hochformat (z. B. 9:16 Story)
            switch count {
            case 2: return [1, 1]
            case 3: return [1, 2]
            case 4: return [2, 2]
            case 5: return [2, 1, 2]
            case 6: return [2, 2, 2]
            case 7: return [2, 3, 2]
            case 8: return [3, 2, 3]
            default: return [3, 3, 3]
            }
        } else if gridAspect <= 1.20 {
            // Hoch/Quadrat (4:5, 1:1)
            switch count {
            case 2: return [2]
            case 3: return [1, 2]
            case 4: return [2, 2]
            case 5: return [2, 1, 2]
            case 6: return [3, 3]
            case 7: return [2, 3, 2]
            case 8: return [3, 2, 3]
            default: return [3, 3, 3]
            }
        } else {
            // Querformat (16:9)
            switch count {
            case 2: return [2]
            case 3: return [3]
            case 4: return [2, 2]
            case 5: return [3, 2]
            case 6: return [3, 3]
            case 7: return [4, 3]
            case 8: return [4, 4]
            default: return [5, 4]
            }
        }
    }

    private static func renderScrapbook(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat,
        context renderContext: BentoRenderContext
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeTopLeftContext(size: canvasSize, colorSpace: colorSpace) else { return nil }

        let variant = ((config.layoutVariant % 4) + 4) % 4
        let isFan = (variant == 1)
        let isCascade = (variant == 2)
        let isPinboard = (variant == 3)
        let minDim = min(canvasSize.width, canvasSize.height)
        let palette = config.theme.resolvedPalette(adaptive: renderContext.adaptivePalette, adaptiveDark: renderContext.adaptiveDarkPalette)

        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        ctx.setFillColor(cgColor(palette.background, in: colorSpace))
        ctx.fill(canvasRect)
        BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: canvasRect)

        let count = max(2, min(BentoCollageLimits.maxPhotos, images.count))
        let pad = round(minDim * 0.058)
        let headerH: CGFloat = config.metadata.hasVisibleHeader ? round(minDim * 0.105) : 0
        let gridArea = CGRect(
            x: pad,
            y: pad + headerH,
            width: canvasSize.width - 2 * pad,
            height: max(80, canvasSize.height - 2 * pad - headerH)
        )

        if headerH > 0 {
            drawHeader(
                metadata: config.metadata,
                in: CGRect(x: pad, y: pad * 0.65, width: gridArea.width, height: headerH * 0.85),
                theme: config.theme,
                palette: palette,
                canvasSize: canvasSize,
                colorSpace: colorSpace,
                context: ctx
            )
        }

        let gridAspect = gridArea.width / max(1, gridArea.height)
        let cardAspectRatio: CGFloat = 1.16

        struct ScrapbookCard {
            let photoIndex: Int
            let rect: CGRect
            let center: CGPoint
            let angle: CGFloat
            let tapeTilt: CGFloat
            let tapeCornerStyle: Int
        }

        var cards: [ScrapbookCard] = []

        if isFan {
            // Fächer-Arrangement: harmonischer Fächerbogen, Hero (Slot 0) groß vorn im Schwerpunkt
            let heroW = min(gridArea.width * 0.56, gridArea.height * 0.56 / cardAspectRatio)
            let heroH = heroW * cardAspectRatio
            let sideCount = count - 1
            let sideW = max(56, min(heroW * 0.82, (gridArea.width * 0.72) / max(1.6, CGFloat(count) * 0.52)))
            let sideH = sideW * cardAspectRatio

            for pIdx in 1..<count {
                let i = pIdx - 1
                let t: CGFloat = sideCount <= 1 ? 0.5 : CGFloat(i) / CGFloat(sideCount - 1) // 0...1
                let signed = (t - 0.5) * 2.0 // -1...1
                let angle = signed * 0.22
                let maxSpreadX = max(20, (gridArea.width - sideW) * 0.44)
                let cx = gridArea.midX + signed * maxSpreadX
                let arcDropY = abs(signed) * (gridArea.height * 0.11)
                let rowLift: CGFloat = (count >= 6 && pIdx.isMultiple(of: 2)) ? -gridArea.height * 0.14 : gridArea.height * 0.04
                let rawCy = gridArea.midY + rowLift + arcDropY
                let minCy = gridArea.minY + sideH * 0.52
                let maxCy = gridArea.maxY - sideH * 0.52
                let cy = min(maxCy, max(minCy, rawCy))
                let rect = CGRect(x: cx - sideW * 0.5, y: cy - sideH * 0.5, width: sideW, height: sideH)
                cards.append(ScrapbookCard(
                    photoIndex: pIdx,
                    rect: rect,
                    center: CGPoint(x: cx, y: cy),
                    angle: angle,
                    tapeTilt: pIdx.isMultiple(of: 2) ? -0.04 : 0.04,
                    tapeCornerStyle: pIdx % 3
                ))
            }

            let heroCenter = CGPoint(x: gridArea.midX, y: min(gridArea.maxY - heroH * 0.52, gridArea.midY + gridArea.height * 0.04))
            let heroRect = CGRect(x: heroCenter.x - heroW * 0.5, y: heroCenter.y - heroH * 0.5, width: heroW, height: heroH)
            cards.append(ScrapbookCard(
                photoIndex: 0,
                rect: heroRect,
                center: heroCenter,
                angle: -0.018,
                tapeTilt: 0.03,
                tapeCornerStyle: 0
            ))
        } else if isCascade {
            // Diagonale Kaskade von links oben nach rechts unten (Hero zentral-unten vorn)
            let w = min(gridArea.width * (count <= 4 ? 0.52 : 0.42), gridArea.height / (cardAspectRatio * max(1.6, CGFloat(count) * 0.42)))
            let h = w * cardAspectRatio
            for idx in 0..<count {
                let frac = CGFloat(idx) / CGFloat(max(1, count - 1))
                let cx = gridArea.minX + w * 0.52 + frac * max(10, gridArea.width - w * 1.04)
                let cy = gridArea.minY + h * 0.52 + frac * max(10, gridArea.height - h * 1.04)
                let rect = CGRect(x: cx - w * 0.5, y: cy - h * 0.5, width: w, height: h)
                let angle: CGFloat = idx.isMultiple(of: 2) ? -0.048 : 0.042
                cards.append(ScrapbookCard(
                    photoIndex: idx,
                    rect: rect,
                    center: CGPoint(x: cx, y: cy),
                    angle: idx == 0 ? -0.022 : angle,
                    tapeTilt: idx.isMultiple(of: 2) ? -0.04 : 0.04,
                    tapeCornerStyle: idx % 3
                ))
            }
        } else {
            // Variante 0 (Tisch) & Variante 3 (Pinboard): Zeilencluster mit optionalem Hero-Row
            let rowCounts = scrapbookRowDistribution(count: count, gridAspect: gridAspect)
            let maxCols = max(1, rowCounts.max() ?? 2)
            let rowCount = max(1, rowCounts.count)

            let singleRowIndices = rowCounts.enumerated().compactMap { $0.element == 1 ? $0.offset : nil }
            let prominentHeroRow: Int? = (rowCounts.count >= 2 && maxCols >= 2) ? singleRowIndices.first : nil

            let horizStepRatio: CGFloat = isPinboard ? 1.04 : 0.90
            let vertStepRatio: CGFloat = isPinboard ? (rowCount >= 3 ? 0.98 : 1.02) : (rowCount >= 3 ? 0.85 : 0.89)

            let maxWFromWidth: CGFloat
            if maxCols == 1 {
                maxWFromWidth = gridArea.width * 0.72
            } else {
                let spanFactorX = 1.0 + horizStepRatio * CGFloat(maxCols - 1)
                maxWFromWidth = (gridArea.width * 0.94) / (1.06 * spanFactorX)
            }

            let heroHeightBonus: CGFloat = prominentHeroRow != nil ? 0.14 : 0.0
            let spanFactorY = 1.0 + vertStepRatio * CGFloat(rowCount - 1) + heroHeightBonus
            let maxHFromHeight = (gridArea.height * 0.92) / (1.04 * spanFactorY)
            let maxWFromHeight = maxHFromHeight / cardAspectRatio

            let baseW = max(32, min(maxWFromWidth, maxWFromHeight))
            let baseH = baseW * cardAspectRatio

            let angles: [CGFloat] = isPinboard
                ? [-0.014, 0.012, -0.010, 0.015, -0.012, 0.011, -0.015, 0.013, -0.010]
                : [-0.068, 0.048, -0.042, 0.062, -0.052, 0.038, -0.060, 0.052, -0.036]

            let rowHeights: [CGFloat] = rowCounts.enumerated().map { rIdx, _ in
                if rIdx == prominentHeroRow {
                    let heroW = min(gridArea.width * 0.74, baseW * 1.18)
                    return heroW * cardAspectRatio
                }
                return baseH
            }
            var totalClusterHeight: CGFloat = rowHeights.first ?? baseH
            for rIdx in 1..<rowHeights.count {
                let avgH = (rowHeights[rIdx - 1] + rowHeights[rIdx]) * 0.5
                totalClusterHeight += avgH * vertStepRatio
            }
            var cursorCenterY = gridArea.minY + max(0, (gridArea.height - totalClusterHeight) * 0.5) + (rowHeights.first ?? baseH) * 0.5

            var orderedPhotoIndices = Array(0..<count)
            if let heroRow = prominentHeroRow {
                let targetFlatIndex = rowCounts.prefix(heroRow).reduce(0, +)
                if targetFlatIndex < orderedPhotoIndices.count, targetFlatIndex != 0 {
                    orderedPhotoIndices.swapAt(0, targetFlatIndex)
                }
            }

            var flatCursor = 0
            for (rIdx, colsInRow) in rowCounts.enumerated() {
                let isProminentHeroRow = (rIdx == prominentHeroRow)
                let w = isProminentHeroRow ? min(gridArea.width * 0.74, baseW * 1.18) : baseW
                let h = w * cardAspectRatio

                let stepX = w * horizStepRatio
                let rowSpanW = w + CGFloat(max(0, colsInRow - 1)) * stepX
                let rowStartCenterX = gridArea.midX - rowSpanW * 0.5 + w * 0.5

                let diagonalShiftX: CGFloat = (colsInRow == 1 && count == 2)
                    ? (rIdx == 0 ? -gridArea.width * 0.08 : gridArea.width * 0.08)
                    : 0

                for col in 0..<colsInRow {
                    guard flatCursor < orderedPhotoIndices.count else { break }
                    let photoIdx = orderedPhotoIndices[flatCursor]
                    flatCursor += 1

                    let staggerY: CGFloat = (!isPinboard && colsInRow >= 3) ? (col.isMultiple(of: 2) ? -h * 0.025 : h * 0.025) : 0
                    let cx = rowStartCenterX + CGFloat(col) * stepX + diagonalShiftX
                    let cy = cursorCenterY + staggerY
                    let rect = CGRect(x: cx - w * 0.5, y: cy - h * 0.5, width: w, height: h)

                    let angle = isProminentHeroRow ? (isPinboard ? -0.010 : -0.026) : angles[photoIdx % angles.count]
                    let tapeTilt: CGFloat = (photoIdx.isMultiple(of: 2) ? -0.04 : 0.04)
                    cards.append(ScrapbookCard(
                        photoIndex: photoIdx,
                        rect: rect,
                        center: CGPoint(x: cx, y: cy),
                        angle: angle,
                        tapeTilt: tapeTilt,
                        tapeCornerStyle: photoIdx % 3
                    ))
                }

                if rIdx + 1 < rowHeights.count {
                    let avgH = (rowHeights[rIdx] + rowHeights[rIdx + 1]) * 0.5
                    cursorCenterY += avgH * vertStepRatio
                }
            }
        }

        // Zeichnen in Z-Order: Nebenfotos zuerst, Hero (photoIndex == 0) zuletzt damit es vorn liegt
        let drawOrder = cards.sorted { lhs, rhs in
            if lhs.photoIndex == 0 { return false }
            if rhs.photoIndex == 0 { return true }
            return lhs.photoIndex < rhs.photoIndex
        }

        for card in drawOrder {
            let idx = card.photoIndex
            let photo = idx < renderContext.photos.count ? renderContext.photos[idx] : nil
            let image = idx < images.count ? images[idx] : nil
            let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
            let saliency = photo.flatMap { renderContext.saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

            ctx.saveGState()
            ctx.translateBy(x: card.center.x, y: card.center.y)
            ctx.rotate(by: card.angle)
            ctx.translateBy(x: -card.center.x, y: -card.center.y)

            // Polaroid-Papier mit weichem Tiefe-Schatten
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: round(minDim * 0.009)),
                blur: round(minDim * 0.024),
                color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.25])!
            )
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.988, 0.982, 0.968, 1.0])!)
            ctx.fill(card.rect)
            ctx.restoreGState()

            let border = max(5, round(card.rect.width * 0.058))
            let bottomBorder = round(border * 2.55)
            let photoRect = CGRect(
                x: card.rect.minX + border,
                y: card.rect.minY + border,
                width: max(8, card.rect.width - 2 * border),
                height: max(8, card.rect.height - border - bottomBorder)
            )
            drawClippedImage(image: image, in: photoRect, cornerRadius: 1, saliency: saliency, crop: crop, colorSpace: colorSpace, ctx: ctx)

            // Dezente Polaroid-Handschrift / Notiz auf dem breiten unteren Rand
            if let photo {
                let city = photo.city?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let stamp = photo.quartzDateStampText ?? ""
                let note = [city, stamp].filter { !$0.isEmpty }.joined(separator: "  ")
                if !note.isEmpty && card.rect.width >= 95 {
                    let noteFont = fittedFont(name: "Menlo-Regular", text: note, preferredSize: max(7, round(bottomBorder * 0.42)), minSize: 6.5, maxWidth: photoRect.width)
                    let ink = CGColor(colorSpace: colorSpace, components: [0.24, 0.23, 0.22, 0.78])!
                    let noteLine = makeLine(text: note, font: noteFont, color: ink)
                    let nw = CGFloat(CTLineGetTypographicBounds(noteLine, nil, nil, nil))
                    let noteY = photoRect.maxY + (bottomBorder + CTFontGetAscent(noteFont)) * 0.5
                    drawTextLine(noteLine, at: CGPoint(x: photoRect.midX - nw * 0.5, y: noteY), in: ctx)
                }
            }

            if isPinboard {
                // Klassische dunkle Fotoecken an den 4 Ecken des Bildes statt Washi-Tape
                let cornerSize = max(5, round(border * 1.15))
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.12, 0.12, 0.14, 0.86])!)
                drawPhotoCorner(at: CGPoint(x: photoRect.minX, y: photoRect.minY), dx: cornerSize, dy: cornerSize, in: ctx)
                drawPhotoCorner(at: CGPoint(x: photoRect.maxX, y: photoRect.minY), dx: -cornerSize, dy: cornerSize, in: ctx)
                drawPhotoCorner(at: CGPoint(x: photoRect.minX, y: photoRect.maxY), dx: cornerSize, dy: -cornerSize, in: ctx)
                drawPhotoCorner(at: CGPoint(x: photoRect.maxX, y: photoRect.maxY), dx: -cornerSize, dy: -cornerSize, in: ctx)
            } else {
                // Organisches Washi-Tape (oben mittig oder leicht schräg)
                let tapeW = card.rect.width * 0.30
                let tapeH = max(7, border * 1.1)
                let tapeOffsetX: CGFloat = card.tapeCornerStyle == 1 ? -card.rect.width * 0.06 : (card.tapeCornerStyle == 2 ? card.rect.width * 0.06 : 0)
                let tapeRect = CGRect(
                    x: card.center.x + tapeOffsetX - tapeW * 0.5,
                    y: card.rect.minY - tapeH * 0.36,
                    width: tapeW,
                    height: tapeH
                )
                ctx.saveGState()
                ctx.translateBy(x: tapeRect.midX, y: tapeRect.midY)
                ctx.rotate(by: card.tapeTilt)
                ctx.translateBy(x: -tapeRect.midX, y: -tapeRect.midY)
                ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [palette.accent.r, palette.accent.g, palette.accent.b, 0.44])!)
                ctx.fill(tapeRect)
                ctx.restoreGState()
            }

            ctx.restoreGState()
        }

        let sortedCards = cards.sorted { $0.photoIndex < $1.photoIndex }
        let slotRects = sortedCards.map(\.rect)
        let slotAngles = sortedCards.map(\.angle)
        let hitTestOrder = drawOrder.reversed().map(\.photoIndex)

        guard let out = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: gridArea,
            headerRect: nil,
            slotRects: slotRects,
            slotAngles: slotAngles,
            hitTestOrder: hitTestOrder,
            variantCount: 4,
            appliedVariant: variant
        )
        return (out, layout)
    }

    private static func drawPhotoCorner(at vertex: CGPoint, dx: CGFloat, dy: CGFloat, in ctx: CGContext) {
        let p = CGMutablePath()
        p.move(to: vertex)
        p.addLine(to: CGPoint(x: vertex.x + dx, y: vertex.y))
        p.addLine(to: CGPoint(x: vertex.x, y: vertex.y + dy))
        p.closeSubpath()
        ctx.addPath(p)
        ctx.fillPath()
    }

    private static func colorLuminance(_ rgb: BentoRGB) -> Double {
        0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b
    }

    // MARK: - Kachel-, Karten- & Effekt-Helfer

    private static func drawTile(
        image: CGImage?,
        in slotRect: CGRect,
        cornerRadius: CGFloat,
        theme: BentoCollageTheme,
        palette: BentoAdaptivePalette,
        minDim: CGFloat,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        colorSpace: CGColorSpace,
        context: CGContext
    ) {
        if theme.drawsTileShadow {
            context.saveGState()
            let shadowColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.12])!
            context.setShadow(offset: .zero, blur: max(6, round(minDim * 0.015)), color: shadowColor)
            let shadowPath = CGPath(roundedRect: slotRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            context.setFillColor(cgColor(palette.background, in: colorSpace))
            context.addPath(shadowPath)
            context.fillPath()
            context.restoreGState()
        }

        let photoRect: CGRect
        let photoCornerRadius: CGFloat

        if theme.drawsPolaroidFrame {
            let framePath = CGPath(roundedRect: slotRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            context.saveGState()
            context.setFillColor(cgColor(palette.accent, in: colorSpace))
            context.addPath(framePath)
            context.fillPath()
            context.restoreGState()

            let border = max(4, round(min(slotRect.width, slotRect.height) * 0.045))
            let bottomBorder = round(border * 1.45)
            photoRect = CGRect(
                x: slotRect.minX + border,
                y: slotRect.minY + border,
                width: max(4, slotRect.width - border * 2),
                height: max(4, slotRect.height - border - bottomBorder)
            )
            photoCornerRadius = max(1, cornerRadius * 0.5)
        } else {
            photoRect = slotRect
            photoCornerRadius = cornerRadius
        }

        drawClippedImage(
            image: image,
            in: photoRect,
            cornerRadius: photoCornerRadius,
            saliency: saliency,
            crop: crop,
            placeholderFallback: BentoRGB(
                r: (palette.background.r * 0.85) + (palette.meta.r * 0.15),
                g: (palette.background.g * 0.85) + (palette.meta.g * 0.15),
                b: (palette.background.b * 0.85) + (palette.meta.b * 0.15)
            ),
            colorSpace: colorSpace,
            ctx: context
        )

        if theme.drawsBrutalistBorder {
            context.saveGState()
            context.setStrokeColor(cgColor(palette.title, in: colorSpace))
            context.setLineWidth(max(2.0, round(minDim * 0.0032)))
            let borderPath = CGPath(
                roundedRect: photoRect.insetBy(dx: 1.0, dy: 1.0),
                cornerWidth: photoCornerRadius,
                cornerHeight: photoCornerRadius,
                transform: nil
            )
            context.addPath(borderPath)
            context.strokePath()
            context.restoreGState()
        } else if theme.drawsHairline {
            context.saveGState()
            let stroke = CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.14])!
            context.setStrokeColor(stroke)
            context.setLineWidth(1.0)
            let hairlinePath = CGPath(
                roundedRect: photoRect.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: photoCornerRadius,
                cornerHeight: photoCornerRadius,
                transform: nil
            )
            context.addPath(hairlinePath)
            context.strokePath()
            context.restoreGState()
        }
    }

    private static func drawMapTile(
        snapshot: CGImage?,
        photos: [BentoPhotoInput],
        in mapRect: CGRect,
        cornerRadius: CGFloat,
        palette: BentoAdaptivePalette,
        theme: BentoCollageTheme,
        minDim: CGFloat,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        if let snapshot {
            drawClippedImage(
                image: snapshot,
                in: mapRect,
                cornerRadius: cornerRadius,
                saliency: CGPoint(x: 0.5, y: 0.5),
                crop: .identity,
                colorSpace: colorSpace,
                ctx: ctx
            )
            return
        }

        // Minimalistischer Vektor-Fallback (Gradnetz + Akzent-Pin + Koordinaten), solange MapKit lädt oder offline ist
        let clipPath = CGPath(roundedRect: mapRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        let base = BentoRGB(
            r: (palette.background.r * 0.88) + (palette.meta.r * 0.12),
            g: (palette.background.g * 0.88) + (palette.meta.g * 0.12),
            b: (palette.background.b * 0.88) + (palette.meta.b * 0.12)
        )
        ctx.setFillColor(cgColor(base, in: colorSpace))
        ctx.fill(mapRect)

        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [palette.meta.r, palette.meta.g, palette.meta.b, 0.22])!)
        ctx.setLineWidth(1.0)
        for i in 1..<4 {
            let x = mapRect.minX + mapRect.width * CGFloat(i) / 4.0
            let y = mapRect.minY + mapRect.height * CGFloat(i) / 4.0
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x, y: mapRect.minY))
            ctx.addLine(to: CGPoint(x: x, y: mapRect.maxY))
            ctx.move(to: CGPoint(x: mapRect.minX, y: y))
            ctx.addLine(to: CGPoint(x: mapRect.maxX, y: y))
            ctx.strokePath()
        }

        let r = max(6, round(min(mapRect.width, mapRect.height) * 0.08))
        ctx.setFillColor(cgColor(palette.accent, in: colorSpace))
        ctx.fillEllipse(in: CGRect(x: mapRect.midX - r, y: mapRect.midY - r, width: r * 2, height: r * 2))

        if let coords = photos.compactMap(\.formattedCoordinates).first {
            let font = CTFontCreateWithName("Menlo-Regular" as CFString, max(8, round(minDim * 0.013)), nil)
            let line = makeLine(text: coords, font: font, color: cgColor(palette.meta, in: colorSpace))
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            drawTextLine(line, at: CGPoint(x: max(mapRect.minX + 6, mapRect.midX - w / 2.0), y: mapRect.maxY - 12), in: ctx)
        }
        ctx.restoreGState()
    }

    private static func drawClippedImage(
        image: CGImage?,
        in rect: CGRect,
        cornerRadius: CGFloat,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        placeholderFallback: BentoRGB = BentoRGB(r: 0.78, g: 0.77, b: 0.75),
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let clipPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        if let image {
            let srcSize = CGSize(width: image.width, height: image.height)
            let cropRect = aspectFillCropRect(imageSize: srcSize, targetSize: rect.size, focusPoint: saliency, crop: crop)
            let cropped = image.cropping(to: cropRect) ?? image

            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(cropped, in: CGRect(origin: .zero, size: rect.size))
            ctx.restoreGState()
        } else {
            ctx.setFillColor(cgColor(placeholderFallback, in: colorSpace))
            ctx.fill(rect)
        }

        ctx.restoreGState()
    }

    private static func makeAmbientBackdrop(image: CGImage, targetSize: CGSize) -> CGImage? {
        let cropRect = aspectFillCropRect(imageSize: CGSize(width: image.width, height: image.height), targetSize: targetSize)
        let cropped = image.cropping(to: cropRect) ?? image
        let ci = CIImage(cgImage: cropped)
        let blur = ci.clampedToExtent()
            .applyingGaussianBlur(sigma: max(18, min(targetSize.width, targetSize.height) * 0.045))
            .cropped(to: ci.extent)
        return sharedCIContext.createCGImage(blur, from: blur.extent)
    }

    private static func drawForegroundCutout(
        image: CGImage,
        mask: CGImage,
        in targetRect: CGRect,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        ctx: CGContext
    ) {
        let srcSize = CGSize(width: image.width, height: image.height)
        let imgCrop = aspectFillCropRect(imageSize: srcSize, targetSize: targetRect.size, focusPoint: saliency, crop: crop)
        let croppedImage = image.cropping(to: imgCrop) ?? image

        let maskSize = CGSize(width: mask.width, height: mask.height)
        let maskCrop = aspectFillCropRect(imageSize: maskSize, targetSize: targetRect.size, focusPoint: saliency, crop: crop)
        let croppedMask = mask.cropping(to: maskCrop) ?? mask

        let ciImage = CIImage(cgImage: croppedImage)
        let ciMask = CIImage(cgImage: croppedMask).transformed(
            by: CGAffineTransform(
                scaleX: ciImage.extent.width / max(1, CGFloat(croppedMask.width)),
                y: ciImage.extent.height / max(1, CGFloat(croppedMask.height))
            )
        )
        let clearBg = CIImage.empty().cropped(to: ciImage.extent)
        guard let blended = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: ciImage,
            kCIInputBackgroundImageKey: clearBg,
            kCIInputMaskImageKey: ciMask
        ])?.outputImage,
        let fgCG = sharedCIContext.createCGImage(blended, from: ciImage.extent) else {
            return
        }

        ctx.saveGState()
        ctx.translateBy(x: targetRect.minX, y: targetRect.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.draw(fgCG, in: CGRect(origin: .zero, size: targetRect.size))
        ctx.restoreGState()
    }

    // MARK: - Header- & Typografie-Rendering

    private static func drawHeader(
        metadata: BentoCollageMetadata,
        in headerRect: CGRect,
        theme: BentoCollageTheme,
        palette: BentoAdaptivePalette,
        canvasSize: CGSize,
        colorSpace: CGColorSpace,
        context: CGContext
    ) {
        let title = metadata.effectiveTitle
        let rawMeta = metadata.effectiveMetaLine
        let meta = theme.uppercaseMeta ? rawMeta.uppercased() : rawMeta

        let minDim = min(canvasSize.width, canvasSize.height)
        let titleFactor: CGFloat = theme.headerStyle == .editorialLarge ? 0.044 : 0.036
        let baseTitleSize = max(16, round(minDim * titleFactor))
        let baseMetaSize = max(10, round(minDim * 0.017))

        if theme.drawsEditorialRule || theme.drawsBrutalistBorder {
            context.saveGState()
            let ruleY: CGFloat = (theme.headerPosition == .top) ? headerRect.maxY - 1 : headerRect.minY + 1
            let ruleColor = theme.drawsBrutalistBorder
                ? palette.title
                : BentoRGB(r: palette.meta.r, g: palette.meta.g, b: palette.meta.b, a: 0.25)
            context.setStrokeColor(cgColor(ruleColor, in: colorSpace))
            context.setLineWidth(max(theme.drawsBrutalistBorder ? 2.0 : 1.0, round(minDim * (theme.drawsBrutalistBorder ? 0.0028 : 0.0012))))
            context.beginPath()
            context.move(to: CGPoint(x: headerRect.minX, y: ruleY))
            context.addLine(to: CGPoint(x: headerRect.maxX, y: ruleY))
            context.strokePath()
            context.restoreGState()
        }

        let titleColor = cgColor(palette.title, in: colorSpace)
        let metaColor = cgColor(palette.meta, in: colorSpace)

        let titleFont: CTFont? = title.isEmpty ? nil : fittedFont(
            name: theme.titleFontName,
            text: title,
            preferredSize: baseTitleSize,
            minSize: 12,
            maxWidth: headerRect.width
        )
        let titleHeight: CGFloat = titleFont.map { CTFontGetSize($0) * 1.18 } ?? 0

        let dotReserve: CGFloat = theme.drawsAccentDot && !meta.isEmpty ? baseMetaSize * 1.4 : 0
        let metaFont: CTFont? = meta.isEmpty ? nil : fittedFont(
            name: theme.metaFontName,
            text: meta,
            preferredSize: baseMetaSize,
            minSize: 9,
            maxWidth: max(40, headerRect.width - dotReserve)
        )
        let metaHeight: CGFloat = metaFont.map { CTFontGetSize($0) * 1.25 } ?? 0

        // Split-Header: Titel links & Meta rechts auf derselben Grundlinie, sofern genug Platz ist
        if theme.headerStyle == .split, let titleFont, let metaFont, !title.isEmpty, !meta.isEmpty {
            let tLine = makeLine(text: title, font: titleFont, color: titleColor)
            let mLine = makeLine(text: meta, font: metaFont, color: metaColor)
            let tw = CGFloat(CTLineGetTypographicBounds(tLine, nil, nil, nil))
            let mw = CGFloat(CTLineGetTypographicBounds(mLine, nil, nil, nil))
            if tw + mw + round(minDim * 0.04) <= headerRect.width {
                let baselineY = headerRect.midY + (CTFontGetAscent(titleFont) - CTFontGetDescent(titleFont)) * 0.45
                drawTextLine(tLine, at: CGPoint(x: headerRect.minX, y: baselineY), in: context)
                drawTextLine(mLine, at: CGPoint(x: headerRect.maxX - mw, y: baselineY), in: context)
                return
            }
        }

        let lineGap: CGFloat = (!title.isEmpty && !meta.isEmpty) ? max(4, round(minDim * 0.007)) : 0
        let totalBlockHeight = titleHeight + lineGap + metaHeight
        let startY = headerRect.minY + max(0, (headerRect.height - totalBlockHeight) / 2.0)

        var cursorY = startY

        if let titleFont, !title.isEmpty {
            let line = makeLine(text: title, font: titleFont, color: titleColor)
            let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let tx: CGFloat = theme.headerStyle == .centered
                ? max(headerRect.minX, headerRect.midX - tw * 0.5)
                : headerRect.minX
            let baselineY = cursorY + CTFontGetAscent(titleFont)
            drawTextLine(line, at: CGPoint(x: tx, y: baselineY), in: context)
            cursorY += titleHeight + lineGap
        }

        if let metaFont, !meta.isEmpty {
            let line = makeLine(text: meta, font: metaFont, color: metaColor)
            let mw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            var metaX: CGFloat = theme.headerStyle == .centered
                ? max(headerRect.minX, headerRect.midX - mw * 0.5)
                : headerRect.minX

            if theme.drawsAccentDot && theme.headerStyle != .centered {
                let dotSize = max(5, round(CTFontGetSize(metaFont) * 0.45))
                let dotY = cursorY + (metaHeight - dotSize) / 2.0
                context.saveGState()
                context.setFillColor(cgColor(palette.accent, in: colorSpace))
                context.fillEllipse(in: CGRect(x: metaX, y: dotY, width: dotSize, height: dotSize))
                context.restoreGState()
                metaX += dotSize + max(6, round(dotSize * 0.9))
            }
            let baselineY = cursorY + CTFontGetAscent(metaFont)
            drawTextLine(line, at: CGPoint(x: metaX, y: baselineY), in: context)
        }
    }

    private static func fittedRect(in container: CGRect, aspect: CGFloat) -> CGRect {
        let safeAspect = (aspect.isFinite && aspect > 0.1) ? aspect : 1.0
        let containerAspect = container.width / max(1, container.height)
        if containerAspect > safeAspect {
            let h = container.height
            let w = h * safeAspect
            return CGRect(x: container.minX + (container.width - w) / 2.0, y: container.minY, width: w, height: h)
        } else {
            let w = container.width
            let h = w / safeAspect
            return CGRect(x: container.minX, y: container.minY + (container.height - h) / 2.0, width: w, height: h)
        }
    }

    private static func makeTopLeftContext(size: CGSize, colorSpace: CGColorSpace) -> CGContext? {
        let width = Int(size.width)
        let height = Int(size.height)
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1.0, y: -1.0)
        return context
    }

    private static func fittedFont(
        name: String,
        text: String,
        preferredSize: CGFloat,
        minSize: CGFloat,
        maxWidth: CGFloat
    ) -> CTFont {
        var size = preferredSize
        while size > minSize {
            let candidate = CTFontCreateWithName(name as CFString, size, nil)
            let attr = CFAttributedStringCreate(nil, text as CFString, [kCTFontAttributeName: candidate] as CFDictionary)
            if let attr {
                let line = CTLineCreateWithAttributedString(attr)
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                if width <= maxWidth {
                    return candidate
                }
            }
            size = max(minSize, size - 1.5)
        }
        return CTFontCreateWithName(name as CFString, minSize, nil)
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

    // MARK: - Export (JPEG / PNG)

    static func renderJPEGData(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.92,
        renderContext: BentoRenderContext = .empty
    ) throws -> Data {
        guard let cgImage = renderCGImage(images: images, config: config, maxDimension: maxDimension, renderContext: renderContext) else {
            throw RenderError.renderFailed
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw RenderError.encodeFailed
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw RenderError.encodeFailed
        }
        return data as Data
    }

    static func renderPNGData(
        images: [CGImage?],
        config: BentoCollageConfig,
        maxDimension: CGFloat = 2048,
        renderContext: BentoRenderContext = .empty
    ) throws -> Data {
        guard let cgImage = renderCGImage(images: images, config: config, maxDimension: maxDimension, renderContext: renderContext) else {
            throw RenderError.renderFailed
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw RenderError.encodeFailed
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw RenderError.encodeFailed
        }
        return data as Data
    }

    static func suggestedFilename(metadata: BentoCollageMetadata, fileExtension: String = "jpg") -> String {
        let baseParts = [metadata.effectiveTitle, metadata.effectiveLocation]
            .filter { !$0.isEmpty }
        let rawBase = baseParts.isEmpty ? "Bento-Collage" : baseParts.joined(separator: "-")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let cleaned = rawBase
            .components(separatedBy: allowed.inverted)
            .joined()
            .replacingOccurrences(of: " ", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let safeBase = cleaned.isEmpty ? "Bento-Collage" : String(cleaned.prefix(64))
        return "\(safeBase).\(fileExtension)"
    }
}
