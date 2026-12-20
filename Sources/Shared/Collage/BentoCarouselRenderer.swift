import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Rendert nahtlose 4:5-Instagram-Carousel-Serien (2–5 Slides) inklusive Over-the-Seam-Layouts,
/// Panorama-Split + Reveal für Einzelfotos, Editor-Schnittvorschau und automatischem Slide-Slicing.
enum BentoCarouselRenderer {

    enum CarouselError: LocalizedError {
        case renderFailed
        case encodeFailed

        var errorDescription: String? {
            switch self {
            case .renderFailed: return "Die Carousel-Serie konnte nicht gerendert werden."
            case .encodeFailed: return "Ein Carousel-Slide konnte nicht exportiert werden."
            }
        }
    }

    /// Berechnet die Pixelgröße eines einzelnen 4:5-Slides (gerade Ganzzahlen).
    static func slideSize(slideMaxHeight: CGFloat) -> CGSize {
        let clampedH = max(240, Int(round(slideMaxHeight / 2.0)) * 2)
        let evenW = max(192, Int(round(CGFloat(clampedH) * 0.8 / 2.0)) * 2)
        return CGSize(width: CGFloat(evenW), height: CGFloat(clampedH))
    }

    static func renderPreviewStripWithGuides(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        slideMaxHeight: CGFloat = 680,
        saliencyById: [String: CGPoint] = [:],
        adaptivePalette: BentoAdaptivePalette? = nil,
        adaptiveDarkPalette: BentoAdaptivePalette? = nil,
        mapSnapshot: CGImage? = nil,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult)? {
        guard let master = renderMasterCanvas(
            images: images,
            photos: photos,
            config: config,
            slideMaxHeight: slideMaxHeight,
            saliencyById: saliencyById,
            adaptivePalette: adaptivePalette,
            adaptiveDarkPalette: adaptiveDarkPalette,
            mapSnapshot: mapSnapshot,
            cropRectProvider: cropRectProvider
        ) else {
            return nil
        }

        let slides = master.slideCount
        let totalW = master.image.width
        let totalH = master.image.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: totalW,
            height: totalH,
            bitsPerComponent: 8,
            bytesPerRow: totalW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (master.image, master.layout)
        }

        ctx.draw(master.image, in: CGRect(x: 0, y: 0, width: totalW, height: totalH))
        ctx.translateBy(x: 0, y: CGFloat(totalH))
        ctx.scaleBy(x: 1.0, y: -1.0)

        let slideW = CGFloat(master.slideWidth)
        let palette = config.theme.resolvedPalette(adaptive: adaptivePalette, adaptiveDark: adaptiveDarkPalette)
        let guideColor = CGColor(colorSpace: colorSpace, components: [palette.accent.r, palette.accent.g, palette.accent.b, 0.88])!

        for i in 1..<slides {
            let x = CGFloat(i) * slideW
            ctx.saveGState()
            ctx.setStrokeColor(guideColor)
            ctx.setLineWidth(max(2.0, CGFloat(totalH) * 0.004))
            ctx.setLineDash(phase: 0, lengths: [10, 8])
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: CGFloat(totalH)))
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Slide-Nummernbadge oben rechts pro Slide
        let badgeFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(11, round(CGFloat(totalH) * 0.024)), nil)
        for i in 0..<slides {
            let label = "\(i + 1)/\(slides)"
            let badgeW = max(36, CGFloat(totalH) * 0.075)
            let badgeH = max(20, CGFloat(totalH) * 0.04)
            let bx = CGFloat(i) * slideW + slideW - badgeW - 12
            let by: CGFloat = 12
            let pillRect = CGRect(x: bx, y: by, width: badgeW, height: badgeH)

            ctx.saveGState()
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.52])!)
            let pill = CGPath(roundedRect: pillRect, cornerWidth: badgeH / 2, cornerHeight: badgeH / 2, transform: nil)
            ctx.addPath(pill)
            ctx.fillPath()
            ctx.restoreGState()

            let attr = CFAttributedStringCreate(nil, label as CFString, [
                kCTFontAttributeName: badgeFont,
                kCTForegroundColorAttributeName: CGColor(colorSpace: colorSpace, components: [1, 1, 1, 0.95])!
            ] as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let tx = pillRect.midX - bounds.width / 2.0
            let ty = pillRect.midY + (CTFontGetAscent(badgeFont) - CTFontGetDescent(badgeFont)) / 2.0

            ctx.saveGState()
            ctx.translateBy(x: tx, y: ty)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        let previewCG = ctx.makeImage() ?? master.image
        return (previewCG, master.layout)
    }

    static func renderMasterCanvas(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        slideMaxHeight: CGFloat = 1350,
        saliencyById: [String: CGPoint] = [:],
        adaptivePalette: BentoAdaptivePalette? = nil,
        adaptiveDarkPalette: BentoAdaptivePalette? = nil,
        mapSnapshot: CGImage? = nil,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) -> (image: CGImage, layout: BentoLayoutResult, slideWidth: Int, slideHeight: Int, slideCount: Int)? {
        let slideCount = min(BentoCollageLimits.maxCarouselSlides, max(BentoCollageLimits.minCarouselSlides, config.carouselSlides))
        let variant = ((config.layoutVariant % 3) + 3) % 3
        let oneSlide = slideSize(slideMaxHeight: slideMaxHeight)
        let slideW = Int(oneSlide.width)
        let slideH = Int(oneSlide.height)
        let totalSize = CGSize(width: CGFloat(slideW * slideCount), height: CGFloat(slideH))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: Int(totalSize.width),
            height: Int(totalSize.height),
            bitsPerComponent: 8,
            bytesPerRow: Int(totalSize.width) * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.translateBy(x: 0, y: totalSize.height)
        ctx.scaleBy(x: 1.0, y: -1.0)

        let palette = config.theme.resolvedPalette(adaptive: adaptivePalette, adaptiveDark: adaptiveDarkPalette)
        let canvasRect = CGRect(origin: .zero, size: totalSize)
        ctx.setFillColor(cgColor(palette.background, in: colorSpace))
        ctx.fill(canvasRect)
        BentoTextureLibrary.drawThemeBackdropTexture(for: config.theme, in: ctx, rect: canvasRect)

        let count = max(1, min(BentoCollageLimits.maxPhotos, max(images.count, photos.count)))
        let pad = round(oneSlide.width * 0.065)
        let cornerR = max(4, round(oneSlide.width * config.theme.tileCornerRadiusRatio))
        var slotRects: [CGRect] = []

        if count == 1 {
            let photo = photos.first
            let image = images.first ?? nil
            let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
            let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

            if variant == 1 {
                // Ausstellung: Einzelfoto gerahmt auf Slide 1, Detail-Ausschnitt zentriert dazwischen, EXIF auf letztem Slide
                let firstRect = CGRect(x: pad * 1.1, y: pad * 1.4, width: CGFloat(slideW) - pad * 2.2, height: CGFloat(slideH) - pad * 3.4)
                drawPhoto(image: image, in: firstRect, cornerRadius: cornerR, saliency: saliency, crop: crop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)
                slotRects.append(firstRect)
                drawEditorialHeaderChip(metadata: config.metadata, slideWidth: CGFloat(slideW), slideHeight: CGFloat(slideH), pad: pad, palette: palette, colorSpace: colorSpace, ctx: ctx)

                for sIdx in 1..<slideCount {
                    let sx = CGFloat(slideW * sIdx) + pad * 1.25
                    let rect = CGRect(x: sx, y: pad * 1.5, width: CGFloat(slideW) - pad * 2.5, height: CGFloat(slideH) - pad * 3.8)
                    let zoomCrop = sIdx < slideCount - 1
                        ? BentoSlotCrop(offsetX: crop.offsetX, offsetY: crop.offsetY, zoom: min(2.4, crop.zoom * 1.6))
                        : crop
                    drawPhoto(image: image, in: rect, cornerRadius: cornerR, saliency: saliency, crop: zoomCrop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)
                    if sIdx == slideCount - 1 {
                        drawRevealFooter(photo: photo, metadata: config.metadata, slideX: CGFloat(slideW * sIdx), slideSize: oneSlide, topY: rect.maxY + round(pad * 0.35), pad: pad, palette: palette, colorSpace: colorSpace, ctx: ctx)
                    }
                }
            } else if variant == 2 && slideCount >= 2 {
                // Detail-Zoom: Slide 1 Vollbild, Slide 2..N-1 Detail-Zoom, letzter Slide EXIF Reveal
                let coverRect = CGRect(x: 0, y: 0, width: CGFloat(slideW), height: CGFloat(slideH))
                drawPhoto(image: image, in: coverRect, cornerRadius: 0, saliency: saliency, crop: crop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)
                slotRects.append(coverRect)
                drawCoverOverlay(metadata: config.metadata, slideRect: coverRect, palette: palette, colorSpace: colorSpace, ctx: ctx)

                for sIdx in 1..<(slideCount - 1) {
                    let midRect = CGRect(x: CGFloat(slideW * sIdx), y: 0, width: CGFloat(slideW), height: CGFloat(slideH))
                    let detailCrop = BentoSlotCrop(offsetX: crop.offsetX, offsetY: crop.offsetY, zoom: 1.85)
                    drawPhoto(image: image, in: midRect, cornerRadius: 0, saliency: saliency, crop: detailCrop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)
                }

                let revealX = CGFloat(slideW * (slideCount - 1))
                let revealRect = CGRect(x: revealX + pad * 1.1, y: pad * 1.4, width: CGFloat(slideW) - pad * 2.2, height: CGFloat(slideH) - pad * 3.8)
                drawPhoto(image: image, in: revealRect, cornerRadius: cornerR, saliency: saliency, crop: crop, cropRectProvider: cropRectProvider, colorSpace: colorSpace, ctx: ctx)
                drawRevealFooter(photo: photo, metadata: config.metadata, slideX: revealX, slideSize: oneSlide, topY: revealRect.maxY + round(pad * 0.35), pad: pad, palette: palette, colorSpace: colorSpace, ctx: ctx)
            } else {
                // 0: Panorama Split über Slides 0..<(slideCount-1) + vollständiger EXIF-Reveal auf letztem Slide
                let splitSlides = max(1, slideCount - 1)
                let splitWidth = CGFloat(slideW * splitSlides)
                let panoRect = CGRect(x: 0, y: 0, width: splitWidth, height: CGFloat(slideH))
                let revealSlideX = CGFloat(slideW * (slideCount - 1))
                let revealRect = CGRect(
                    x: revealSlideX + pad * 1.1,
                    y: pad * 1.4,
                    width: CGFloat(slideW) - pad * 2.2,
                    height: CGFloat(slideH) - pad * 3.8
                )

                drawPhoto(
                    image: image,
                    in: panoRect,
                    cornerRadius: 0,
                    saliency: saliency,
                    crop: crop,
                    cropRectProvider: cropRectProvider,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
                slotRects.append(panoRect)

                drawCoverOverlay(
                    metadata: config.metadata,
                    slideRect: CGRect(x: 0, y: 0, width: CGFloat(slideW), height: CGFloat(slideH)),
                    palette: palette,
                    colorSpace: colorSpace,
                    ctx: ctx
                )

                drawPhoto(
                    image: image,
                    in: revealRect,
                    cornerRadius: round(oneSlide.width * 0.014),
                    saliency: saliency,
                    crop: crop,
                    cropRectProvider: cropRectProvider,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
                drawRevealFooter(
                    photo: photo,
                    metadata: config.metadata,
                    slideX: revealSlideX,
                    slideSize: oneSlide,
                    topY: revealRect.maxY + round(pad * 0.35),
                    pad: pad,
                    palette: palette,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            }
        } else {
            // Multi-Foto Spread (0: Over-the-Seam, 1: Ausstellungswand, 2: Panorama-Opener + Grid)
            let normalizedRects: [CGRect]
            switch variant {
            case 1:
                normalizedRects = galleryWallSpreadRects(photoCount: count, slideCount: slideCount)
            case 2:
                normalizedRects = panoramaOpenerSpreadRects(photoCount: count, slideCount: slideCount)
            default:
                normalizedRects = multiPhotoSpreadRects(photoCount: count, slideCount: slideCount)
            }

            for idx in 0..<min(count, normalizedRects.count) {
                let norm = normalizedRects[idx]
                let useFullBleedHero = (variant == 2 && idx == 0)
                let rect = useFullBleedHero
                    ? CGRect(x: norm.minX * CGFloat(slideW), y: 0, width: norm.width * CGFloat(slideW), height: CGFloat(slideH))
                    : CGRect(
                        x: norm.minX * CGFloat(slideW),
                        y: pad + norm.minY * (CGFloat(slideH) - 2 * pad),
                        width: norm.width * CGFloat(slideW),
                        height: norm.height * (CGFloat(slideH) - 2 * pad)
                    )
                slotRects.append(rect)

                let photo = idx < photos.count ? photos[idx] : nil
                let image = idx < images.count ? images[idx] : nil
                let crop = photo.flatMap { config.slotCrops[$0.id] } ?? .identity
                let saliency = photo.flatMap { saliencyById[$0.id] } ?? CGPoint(x: 0.5, y: 0.5)

                if config.theme.drawsTileShadow && !useFullBleedHero {
                    ctx.saveGState()
                    ctx.setShadow(
                        offset: CGSize(width: 0, height: 4),
                        blur: 14,
                        color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.16])!
                    )
                    ctx.setFillColor(cgColor(palette.background, in: colorSpace))
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil))
                    ctx.fillPath()
                    ctx.restoreGState()
                }

                drawPhoto(
                    image: image,
                    in: rect,
                    cornerRadius: useFullBleedHero ? 0 : cornerR,
                    saliency: saliency,
                    crop: crop,
                    cropRectProvider: cropRectProvider,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            }

            if variant == 2 {
                drawCoverOverlay(
                    metadata: config.metadata,
                    slideRect: CGRect(x: 0, y: 0, width: CGFloat(slideW), height: CGFloat(slideH)),
                    palette: palette,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            } else {
                drawEditorialHeaderChip(
                    metadata: config.metadata,
                    slideWidth: CGFloat(slideW),
                    slideHeight: CGFloat(slideH),
                    pad: pad,
                    palette: palette,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            }

            if let mapSnapshot, config.metadata.showMapTile {
                let mapW = CGFloat(slideW) * 0.42
                let mapH = mapW * 0.72
                let mapRect = CGRect(
                    x: CGFloat(slideW * slideCount) - mapW - pad,
                    y: CGFloat(slideH) - mapH - pad,
                    width: mapW,
                    height: mapH
                )
                drawPhoto(
                    image: mapSnapshot,
                    in: mapRect,
                    cornerRadius: cornerR,
                    saliency: CGPoint(x: 0.5, y: 0.5),
                    crop: .identity,
                    cropRectProvider: cropRectProvider,
                    colorSpace: colorSpace,
                    ctx: ctx
                )
            }
        }

        guard let masterCG = ctx.makeImage() else { return nil }
        let layout = BentoLayoutResult(
            canvasSize: totalSize,
            gridRect: CGRect(origin: .zero, size: totalSize),
            headerRect: nil,
            slotRects: slotRects,
            variantCount: 3,
            appliedVariant: variant
        )
        return (masterCG, layout, slideW, slideH, slideCount)
    }

    /// Schneidet die breite Master-Leinwand exakt in `slideCount` einzelne 4:5-Bilder.
    static func sliceSlides(from master: CGImage, slideCount: Int) -> [CGImage] {
        let count = max(1, slideCount)
        let slideW = master.width / count
        let slideH = master.height
        guard slideW > 0, slideH > 0 else { return [] }

        return (0..<count).compactMap { idx in
            let cropRect = CGRect(x: idx * slideW, y: 0, width: slideW, height: slideH)
            return master.cropping(to: cropRect)
        }
    }

    static func renderSlideJPEGDatas(
        images: [CGImage?],
        photos: [BentoPhotoInput],
        config: BentoCollageConfig,
        slideMaxHeight: CGFloat = 1350,
        quality: CGFloat = 0.92,
        saliencyById: [String: CGPoint] = [:],
        adaptivePalette: BentoAdaptivePalette? = nil,
        mapSnapshot: CGImage? = nil,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect
    ) throws -> [Data] {
        guard let master = renderMasterCanvas(
            images: images,
            photos: photos,
            config: config,
            slideMaxHeight: slideMaxHeight,
            saliencyById: saliencyById,
            adaptivePalette: adaptivePalette,
            mapSnapshot: mapSnapshot,
            cropRectProvider: cropRectProvider
        ) else {
            throw CarouselError.renderFailed
        }

        let slides = sliceSlides(from: master.image, slideCount: master.slideCount)
        guard slides.count == master.slideCount else {
            throw CarouselError.renderFailed
        }

        return try slides.map { slideCG in
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw CarouselError.encodeFailed
            }
            CGImageDestinationAddImage(dest, slideCG, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw CarouselError.encodeFailed
            }
            return data as Data
        }
    }

    // MARK: - Over-the-Seam-Layoutgeometrie (X in Slide-Einheiten 0...slideCount)

    private static func multiPhotoSpreadRects(photoCount: Int, slideCount: Int) -> [CGRect] {
        let s = CGFloat(slideCount)
        var rects: [CGRect] = []

        // Slide 1 + Brücke über Schnittkante zu Slide 2: großes Hero-Bild ragt bewusst nach Slide 2 (bis x = 1.42)
        rects.append(CGRect(x: 0.08, y: 0.16, width: min(s - 0.16, 1.32), height: 0.78))

        // Rechts auf Slide 1 / Brücke unten oder auf Slide 2 oben
        if photoCount >= 2 {
            rects.append(CGRect(x: 1.46, y: 0.08, width: min(0.88, s - 1.54), height: 0.44))
        }
        if photoCount >= 3 {
            // Überspannt Schnittkante 2 -> 3 (wenn ≥ 3 Slides), sonst auf Slide 2 unten
            let startX: CGFloat = slideCount >= 3 ? 1.56 : 1.06
            let w: CGFloat = slideCount >= 3 ? 0.92 : 0.86
            rects.append(CGRect(x: startX, y: 0.56, width: min(w, s - startX - 0.08), height: 0.38))
        }

        // Restliche Fotos gleichmäßig über verbleibende Breite auf Slides 2..N verteilen
        let remaining = photoCount - rects.count
        if remaining > 0 {
            let zoneStart: CGFloat = slideCount >= 3 ? 2.54 : 1.94
            let availableW = max(0.7, s - zoneStart - 0.08)
            let cols = max(1, Int(ceil(Double(remaining) / 2.0)))
            let colW = (availableW - CGFloat(cols - 1) * 0.05) / CGFloat(cols)

            for i in 0..<remaining {
                let col = i / 2
                let row = i % 2
                let isOnlyInCol = (i == remaining - 1) && (row == 0)
                let x = zoneStart + CGFloat(col) * (colW + 0.05)
                let y: CGFloat = row == 0 ? 0.08 : 0.52
                let h: CGFloat = isOnlyInCol ? 0.84 : 0.40
                rects.append(CGRect(x: x, y: y, width: max(0.28, colW), height: h))
            }
        }

        return rects
    }

    private static func galleryWallSpreadRects(photoCount: Int, slideCount: Int) -> [CGRect] {
        let s = CGFloat(slideCount)
        let startX: CGFloat = 0.08
        let usableW = max(0.8, s - startX - 0.08)
        let gap: CGFloat = 0.08
        let itemW = (usableW - CGFloat(max(0, photoCount - 1)) * gap) / CGFloat(photoCount)
        return (0..<photoCount).map { idx in
            let isHero = (idx == 0)
            let h: CGFloat = isHero ? 0.64 : (idx.isMultiple(of: 2) ? 0.52 : 0.44)
            let y: CGFloat = isHero ? 0.24 : (0.56 - h * 0.5)
            let x = startX + CGFloat(idx) * (itemW + gap)
            return CGRect(x: x, y: y, width: itemW, height: h)
        }
    }

    private static func panoramaOpenerSpreadRects(photoCount: Int, slideCount: Int) -> [CGRect] {
        let s = CGFloat(slideCount)
        var rects: [CGRect] = [
            CGRect(x: 0, y: 0, width: min(s - 0.55, 1.48), height: 1.0)
        ]
        let rem = max(0, photoCount - 1)
        if rem > 0 {
            let zoneStart: CGFloat = min(s - 0.45, 1.54)
            let availW = max(0.35, s - zoneStart - 0.08)
            let cols = max(1, Int(ceil(Double(rem) / 2.0)))
            let colW = (availW - CGFloat(cols - 1) * 0.05) / CGFloat(cols)
            for i in 0..<rem {
                let col = i / 2
                let row = i % 2
                let isOnly = (i == rem - 1) && (row == 0)
                let x = zoneStart + CGFloat(col) * (colW + 0.05)
                let y: CGFloat = row == 0 ? 0.08 : 0.52
                let h: CGFloat = isOnly ? 0.84 : 0.40
                rects.append(CGRect(x: x, y: y, width: max(0.24, colW), height: h))
            }
        }
        return rects
    }

    // MARK: - Zeichnen-Helfer

    private static func drawPhoto(
        image: CGImage?,
        in rect: CGRect,
        cornerRadius: CGFloat,
        saliency: CGPoint,
        crop: BentoSlotCrop,
        cropRectProvider: (CGSize, CGSize, CGPoint, BentoSlotCrop) -> CGRect,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let clip = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(clip)
        ctx.clip()

        if let image {
            let srcSize = CGSize(width: image.width, height: image.height)
            let cropRect = cropRectProvider(srcSize, rect.size, saliency, crop)
            let cropped = image.cropping(to: cropRect) ?? image
            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(cropped, in: CGRect(origin: .zero, size: rect.size))
            ctx.restoreGState()
        } else {
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.5, 0.5, 0.5, 0.2])!)
            ctx.fill(rect)
        }
        ctx.restoreGState()
    }

    private static func drawCoverOverlay(
        metadata: BentoCollageMetadata,
        slideRect: CGRect,
        palette: BentoAdaptivePalette,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        // Unten weicher dunkler Verlauf für lesbare Cover-Typo + SWIPE →
        let gradRect = CGRect(x: slideRect.minX, y: slideRect.height * 0.62, width: slideRect.width, height: slideRect.height * 0.38)
        if let grad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0])!,
                CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.62])!
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.saveGState()
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: gradRect.minY), end: CGPoint(x: 0, y: gradRect.maxY), options: [])
            ctx.restoreGState()
        }

        let pad = round(slideRect.width * 0.07)
        let title = metadata.effectiveTitle
        let meta = metadata.effectiveMetaLine
        let white = CGColor(colorSpace: colorSpace, components: [0.98, 0.97, 0.95, 1.0])!
        let subWhite = CGColor(colorSpace: colorSpace, components: [0.92, 0.90, 0.87, 0.85])!

        var y = slideRect.maxY - pad - round(slideRect.width * 0.04)
        let swipeFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(10, round(slideRect.width * 0.022)), nil)
        let swipeLine = makeLine(text: "SWIPE  →", font: swipeFont, color: cgColor(palette.accent, in: colorSpace))
        drawTextLine(swipeLine, at: CGPoint(x: pad, y: y), in: ctx)

        if !meta.isEmpty {
            y -= round(slideRect.width * 0.046)
            let metaFont = CTFontCreateWithName("HelveticaNeue" as CFString, max(11, round(slideRect.width * 0.024)), nil)
            let metaLine = makeLine(text: meta, font: metaFont, color: subWhite)
            drawTextLine(metaLine, at: CGPoint(x: pad, y: y), in: ctx)
        }

        if !title.isEmpty {
            y -= round(slideRect.width * 0.068)
            let titleFont = CTFontCreateWithName("Georgia-Bold" as CFString, max(18, round(slideRect.width * 0.054)), nil)
            let titleLine = makeLine(text: title, font: titleFont, color: white)
            drawTextLine(titleLine, at: CGPoint(x: pad, y: y), in: ctx)
        }
    }

    private static func drawRevealFooter(
        photo: BentoPhotoInput?,
        metadata: BentoCollageMetadata,
        slideX: CGFloat,
        slideSize: CGSize,
        topY: CGFloat,
        pad: CGFloat,
        palette: BentoAdaptivePalette,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let titleColor = cgColor(palette.title, in: colorSpace)
        let metaColor = cgColor(palette.meta, in: colorSpace)
        var y = topY + round(slideSize.width * 0.03)

        let camera = metadata.showExif ? (photo?.formattedCameraLine ?? "") : ""
        let exposure = metadata.showExif ? (photo?.formattedExposureLine ?? "") : ""
        let headline = camera.isEmpty ? metadata.effectiveTitle : camera
        let subline = exposure.isEmpty ? metadata.effectiveMetaLine : exposure

        if !headline.isEmpty {
            let font = CTFontCreateWithName("Georgia-Bold" as CFString, max(13, round(slideSize.width * 0.032)), nil)
            drawTextLine(makeLine(text: headline, font: font, color: titleColor), at: CGPoint(x: slideX + pad * 1.1, y: y), in: ctx)
            y += round(slideSize.width * 0.042)
        }
        if !subline.isEmpty {
            let font = CTFontCreateWithName("Menlo-Regular" as CFString, max(10, round(slideSize.width * 0.020)), nil)
            drawTextLine(makeLine(text: subline, font: font, color: metaColor), at: CGPoint(x: slideX + pad * 1.1, y: y), in: ctx)
        }
    }

    private static func drawEditorialHeaderChip(
        metadata: BentoCollageMetadata,
        slideWidth: CGFloat,
        slideHeight: CGFloat,
        pad: CGFloat,
        palette: BentoAdaptivePalette,
        colorSpace: CGColorSpace,
        ctx: CGContext
    ) {
        let title = metadata.effectiveTitle
        let meta = metadata.effectiveMetaLine
        guard !title.isEmpty || !meta.isEmpty else { return }

        let titleFont = CTFontCreateWithName("Georgia-Bold" as CFString, max(15, round(slideWidth * 0.044)), nil)
        let metaFont = CTFontCreateWithName("HelveticaNeue" as CFString, max(10, round(slideWidth * 0.022)), nil)

        var y = pad * 0.72 + CTFontGetAscent(titleFont)
        if !title.isEmpty {
            drawTextLine(makeLine(text: title, font: titleFont, color: cgColor(palette.title, in: colorSpace)), at: CGPoint(x: pad, y: y), in: ctx)
            y += round(slideWidth * 0.042)
        }
        if !meta.isEmpty {
            drawTextLine(makeLine(text: meta, font: metaFont, color: cgColor(palette.meta, in: colorSpace)), at: CGPoint(x: pad, y: y), in: ctx)
        }

        // Dezenter Swipe-Pfeil unten rechts auf Slide 1
        let swipeFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, max(9, round(slideWidth * 0.020)), nil)
        let swipeLine = makeLine(text: "→", font: swipeFont, color: cgColor(palette.accent, in: colorSpace))
        drawTextLine(swipeLine, at: CGPoint(x: slideWidth - pad * 1.1, y: slideHeight - pad * 0.35), in: ctx)
    }

    private static func makeLine(text: String, font: CTFont, color: CGColor) -> CTLine {
        let attr = CFAttributedStringCreate(nil, text as CFString, [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ] as CFDictionary)!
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
