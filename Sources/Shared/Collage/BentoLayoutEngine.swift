import Foundation
import CoreGraphics

/// Ergebnis einer berechneten Bento-Geometrie (Top-Left-Koordinatensystem in Pixeln).
struct BentoLayoutResult: Equatable, Sendable {
    let canvasSize: CGSize
    let gridRect: CGRect
    let headerRect: CGRect?
    let slotRects: [CGRect]
    let slotAngles: [CGFloat]
    let hitTestOrder: [Int]
    let mapTileRect: CGRect?
    let variantCount: Int
    let appliedVariant: Int

    init(
        canvasSize: CGSize,
        gridRect: CGRect,
        headerRect: CGRect?,
        slotRects: [CGRect],
        slotAngles: [CGFloat] = [],
        hitTestOrder: [Int] = [],
        mapTileRect: CGRect? = nil,
        variantCount: Int,
        appliedVariant: Int
    ) {
        self.canvasSize = canvasSize
        self.gridRect = gridRect
        self.headerRect = headerRect
        self.slotRects = slotRects
        self.slotAngles = slotAngles
        self.hitTestOrder = hitTestOrder
        self.mapTileRect = mapTileRect
        self.variantCount = variantCount
        self.appliedVariant = appliedVariant
    }
}

/// Berechnet überlappungsfreie, lückenlose Bento-Grid-Layouts für 1–9 Fotos.
enum BentoLayoutEngine {

    private struct NormalizedRect {
        let x: CGFloat
        let y: CGFloat
        let w: CGFloat
        let h: CGFloat

        var minX: CGFloat { x }
        var maxX: CGFloat { x + w }
        var minY: CGFloat { y }
        var maxY: CGFloat { y + h }
    }

    private struct NamedTemplate {
        let name: String
        let rects: [NormalizedRect]
    }

    static func variantCount(for photoCount: Int) -> Int {
        let clamped = max(1, min(BentoCollageLimits.maxPhotos, photoCount))
        return templates(for: clamped, canvasAspect: 1.0).count
    }

    static func variantNames(
        for photoCount: Int,
        canvasAspect: CGFloat = 1.0,
        heroAspect: CGFloat? = nil
    ) -> [String] {
        let clamped = max(1, min(BentoCollageLimits.maxPhotos, photoCount))
        return templates(for: clamped, canvasAspect: canvasAspect, heroAspect: heroAspect).map(\.name)
    }

    static func calculateLayout(
        photoCount: Int,
        config: BentoCollageConfig,
        maxDimension: CGFloat = 2048,
        photoAspectRatios: [CGFloat] = [],
        includeMapTile: Bool = false
    ) -> BentoLayoutResult {
        let clampedCount = max(1, min(BentoCollageLimits.maxPhotos, photoCount))
        let totalCells = includeMapTile ? min(BentoCollageLimits.maxPhotos, clampedCount + 1) : clampedCount
        let canvasSize = config.aspect.canvasSize(maxDimension: maxDimension)
        let minDim = min(canvasSize.width, canvasSize.height)

        let outerPadding = max(10, round(minDim * config.theme.outerPaddingRatio * config.spacing.paddingMultiplier))
        let gap = max(4, round(minDim * config.theme.tileGapRatio * config.spacing.gapMultiplier))

        let innerWidth = max(40, canvasSize.width - 2 * outerPadding)
        let innerHeight = max(40, canvasSize.height - 2 * outerPadding)

        let headerRect: CGRect?
        let gridRect: CGRect

        if config.metadata.hasVisibleHeader {
            let hasTitle = !config.metadata.effectiveTitle.isEmpty
            let hasMeta = !config.metadata.effectiveMetaLine.isEmpty
            let headerFactor: CGFloat = (hasTitle && hasMeta) ? 0.125 : 0.082
            let rawHeaderHeight = round(canvasSize.height * headerFactor)
            let minHeaderH: CGFloat = (hasTitle && hasMeta) ? 68 : 44
            let maxHeaderH: CGFloat = round(innerHeight * 0.24)
            let headerHeight = min(maxHeaderH, max(minHeaderH, rawHeaderHeight))
            let headerSpacing = max(8, round(gap * 1.1))

            switch config.theme.headerPosition {
            case .top:
                headerRect = CGRect(
                    x: outerPadding,
                    y: outerPadding,
                    width: innerWidth,
                    height: headerHeight
                )
                gridRect = CGRect(
                    x: outerPadding,
                    y: outerPadding + headerHeight + headerSpacing,
                    width: innerWidth,
                    height: max(40, innerHeight - headerHeight - headerSpacing)
                )
            case .bottom:
                gridRect = CGRect(
                    x: outerPadding,
                    y: outerPadding,
                    width: innerWidth,
                    height: max(40, innerHeight - headerHeight - headerSpacing)
                )
                headerRect = CGRect(
                    x: outerPadding,
                    y: outerPadding + gridRect.height + headerSpacing,
                    width: innerWidth,
                    height: headerHeight
                )
            }
        } else {
            headerRect = nil
            gridRect = CGRect(x: outerPadding, y: outerPadding, width: innerWidth, height: innerHeight)
        }

        let variants = templates(
            for: totalCells,
            canvasAspect: canvasSize.width / max(1, canvasSize.height),
            heroAspect: photoAspectRatios.first
        )
        let safeVariant = ((config.layoutVariant % variants.count) + variants.count) % variants.count
        let chosen = variants[safeVariant].rects

        let halfGap = gap / 2.0
        let edgeEpsilon: CGFloat = 0.0005

        let allRects: [CGRect] = chosen.map { norm in
            let rawMinX = gridRect.minX + norm.minX * gridRect.width + (norm.minX > edgeEpsilon ? halfGap : 0)
            let rawMaxX = gridRect.minX + norm.maxX * gridRect.width - (norm.maxX < 1.0 - edgeEpsilon ? halfGap : 0)
            let rawMinY = gridRect.minY + norm.minY * gridRect.height + (norm.minY > edgeEpsilon ? halfGap : 0)
            let rawMaxY = gridRect.minY + norm.maxY * gridRect.height - (norm.maxY < 1.0 - edgeEpsilon ? halfGap : 0)

            // `ceil` für linke/obere und `floor` für rechte/untere Kante verhindert Rundungs-Überlappungen.
            let minX = ceil(rawMinX)
            let maxX = max(minX + 4, floor(rawMaxX))
            let minY = ceil(rawMinY)
            let maxY = max(minY + 4, floor(rawMaxY))

            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        let mapTileRect: CGRect?
        let slotRects: [CGRect]
        if includeMapTile && allRects.count >= 2 {
            if clampedCount == BentoCollageLimits.maxPhotos {
                // Bei vollen 9 Fotos bleibt der letzte Slot-Platz als Map-Kachel erhalten oder wir nehmen den letzten Slot nicht weg:
                // Damit slotRects.count == photoCount invariant bleibt, teilen wir bei 9 Fotos keine extra Zelle ab.
                slotRects = Array(allRects.prefix(clampedCount))
                mapTileRect = nil
            } else {
                slotRects = Array(allRects.dropLast())
                mapTileRect = allRects.last
            }
        } else {
            slotRects = Array(allRects.prefix(clampedCount))
            mapTileRect = nil
        }

        return BentoLayoutResult(
            canvasSize: canvasSize,
            gridRect: gridRect,
            headerRect: headerRect,
            slotRects: slotRects,
            mapTileRect: mapTileRect,
            variantCount: variants.count,
            appliedVariant: safeVariant
        )
    }

    /// Hit-Testing in Canvas-Pixelkoordinaten (Top-Left) für Tap-to-Swap / Klick-to-Swap.
    /// Berücksichtigt bei überlappenden oder gedrehten Karten (`scrapbook`) die Z-Order sowie Rotation.
    static func slotIndex(at point: CGPoint, in layout: BentoLayoutResult) -> Int? {
        let indices = layout.hitTestOrder.isEmpty ? Array(layout.slotRects.indices) : layout.hitTestOrder
        for idx in indices {
            guard layout.slotRects.indices.contains(idx) else { continue }
            let rect = layout.slotRects[idx]
            let angle = layout.slotAngles.indices.contains(idx) ? layout.slotAngles[idx] : 0
            if abs(angle) > 0.0001 {
                let dx = point.x - rect.midX
                let dy = point.y - rect.midY
                let cosA = cos(-angle)
                let sinA = sin(-angle)
                let localPoint = CGPoint(
                    x: rect.midX + dx * cosA - dy * sinA,
                    y: rect.midY + dx * sinA + dy * cosA
                )
                if rect.contains(localPoint) {
                    return idx
                }
            } else if rect.contains(point) {
                return idx
            }
        }
        return nil
    }

    // MARK: - Bento-Grid-Vorlagen (1–9 Fotos, je exakt partitioniert)

    private static func templates(
        for count: Int,
        canvasAspect: CGFloat,
        heroAspect: CGFloat? = nil
    ) -> [NamedTemplate] {
        let preferVerticalSplit = canvasAspect >= 1.15 || (heroAspect ?? 1.0) < 0.9

        switch count {
        case 1:
            let full = NamedTemplate(
                name: "Vollbild",
                rects: [NormalizedRect(x: 0, y: 0, w: 1, h: 1)]
            )
            let insetCentered = NamedTemplate(
                name: "Passepartout",
                rects: [NormalizedRect(x: 0.08, y: 0.08, w: 0.84, h: 0.84)]
            )
            let editorialInset = NamedTemplate(
                name: canvasAspect < 0.9 ? "Hoch-Fokus" : "Breit-Fokus",
                rects: canvasAspect < 0.9
                    ? [NormalizedRect(x: 0.05, y: 0.14, w: 0.90, h: 0.72)]
                    : [NormalizedRect(x: 0.14, y: 0.05, w: 0.72, h: 0.90)]
            )
            return [full, insetCentered, editorialInset]

        case 2:
            let heroLeft = NamedTemplate(
                name: "Hero Links",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.62, h: 1.0),
                    NormalizedRect(x: 0.62, y: 0, w: 0.38, h: 1.0),
                ]
            )
            let heroTop = NamedTemplate(
                name: "Hero Oben",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.62),
                    NormalizedRect(x: 0, y: 0.62, w: 1.0, h: 0.38),
                ]
            )
            let splitVertical = NamedTemplate(
                name: "50/50 Spalten",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 1.0),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 1.0),
                ]
            )
            let splitHorizontal = NamedTemplate(
                name: "50/50 Reihen",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.50),
                    NormalizedRect(x: 0, y: 0.50, w: 1.0, h: 0.50),
                ]
            )
            let panoramaDetail = NamedTemplate(
                name: "Fokus + Streifen",
                rects: canvasAspect >= 1.05
                    ? [
                        NormalizedRect(x: 0, y: 0, w: 0.74, h: 1.0),
                        NormalizedRect(x: 0.74, y: 0, w: 0.26, h: 1.0),
                    ]
                    : [
                        NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.72),
                        NormalizedRect(x: 0, y: 0.72, w: 1.0, h: 0.28),
                    ]
            )
            return preferVerticalSplit
                ? [heroLeft, heroTop, splitVertical, splitHorizontal, panoramaDetail]
                : [heroTop, heroLeft, splitHorizontal, splitVertical, panoramaDetail]

        case 3:
            let heroLeft = NamedTemplate(
                name: "Hero Links",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.60, h: 1.0),
                    NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 0.50),
                    NormalizedRect(x: 0.60, y: 0.50, w: 0.40, h: 0.50),
                ]
            )
            let heroTop = NamedTemplate(
                name: "Hero Oben",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.58),
                    NormalizedRect(x: 0, y: 0.58, w: 0.50, h: 0.42),
                    NormalizedRect(x: 0.50, y: 0.58, w: 0.50, h: 0.42),
                ]
            )
            let heroRight = NamedTemplate(
                name: "Hero Rechts",
                rects: [
                    NormalizedRect(x: 0.40, y: 0, w: 0.60, h: 1.0),
                    NormalizedRect(x: 0, y: 0, w: 0.40, h: 0.50),
                    NormalizedRect(x: 0, y: 0.50, w: 0.40, h: 0.50),
                ]
            )
            let triptych = NamedTemplate(
                name: "Triptychon",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0 / 3.0, h: 1.0),
                    NormalizedRect(x: 1.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 1.0),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 1.0),
                ]
            )
            let bands = NamedTemplate(
                name: "3 Streifen",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 1.0 / 3.0, w: 1.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 2.0 / 3.0, w: 1.0, h: 1.0 / 3.0),
                ]
            )
            return preferVerticalSplit
                ? [heroLeft, heroTop, heroRight, triptych, bands]
                : [heroTop, heroLeft, heroRight, triptych, bands]

        case 4:
            let bentoSplit = NamedTemplate(
                name: "Asymmetrisch",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.62, h: 0.52),
                    NormalizedRect(x: 0.62, y: 0, w: 0.38, h: 0.52),
                    NormalizedRect(x: 0, y: 0.52, w: 0.38, h: 0.48),
                    NormalizedRect(x: 0.38, y: 0.52, w: 0.62, h: 0.48),
                ]
            )
            let heroTop = NamedTemplate(
                name: "Hero Oben",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.56),
                    NormalizedRect(x: 0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                ]
            )
            let heroLeft3 = NamedTemplate(
                name: "Hero Links",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.58, h: 1.0),
                    NormalizedRect(x: 0.58, y: 0, w: 0.42, h: 1.0 / 3.0),
                    NormalizedRect(x: 0.58, y: 1.0 / 3.0, w: 0.42, h: 1.0 / 3.0),
                    NormalizedRect(x: 0.58, y: 2.0 / 3.0, w: 0.42, h: 1.0 / 3.0),
                ]
            )
            let uniform2x2 = NamedTemplate(
                name: "2×2 Klassik",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.50),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 0.50),
                    NormalizedRect(x: 0, y: 0.50, w: 0.50, h: 0.50),
                    NormalizedRect(x: 0.50, y: 0.50, w: 0.50, h: 0.50),
                ]
            )
            let strips4 = NamedTemplate(
                name: canvasAspect >= 1.15 ? "4 Spalten" : "4 Streifen",
                rects: canvasAspect >= 1.15
                    ? (0..<4).map { NormalizedRect(x: CGFloat($0) * 0.25, y: 0, w: 0.25, h: 1.0) }
                    : (0..<4).map { NormalizedRect(x: 0, y: CGFloat($0) * 0.25, w: 1.0, h: 0.25) }
            )
            return [bentoSplit, heroTop, heroLeft3, uniform2x2, strips4]

        case 5:
            let topHeroThreeBottom = NamedTemplate(
                name: "Hero + 3 Unten",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.62, h: 0.56),
                    NormalizedRect(x: 0.62, y: 0, w: 0.38, h: 0.56),
                    NormalizedRect(x: 0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                ]
            )
            let leftHeroStack = NamedTemplate(
                name: "Links Groß",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.54, h: 0.62),
                    NormalizedRect(x: 0.54, y: 0, w: 0.46, h: 1.0 / 3.0),
                    NormalizedRect(x: 0.54, y: 1.0 / 3.0, w: 0.46, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 0.62, w: 0.54, h: 0.38),
                    NormalizedRect(x: 0.54, y: 2.0 / 3.0, w: 0.46, h: 1.0 / 3.0),
                ]
            )
            let centerBand = NamedTemplate(
                name: "Mitte Fokus",
                rects: [
                    NormalizedRect(x: 0, y: 0.30, w: 1.0, h: 0.40),
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.30),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 0.30),
                    NormalizedRect(x: 0, y: 0.70, w: 0.50, h: 0.30),
                    NormalizedRect(x: 0.50, y: 0.70, w: 0.50, h: 0.30),
                ]
            )
            let twoPlusThree = NamedTemplate(
                name: "2 Oben + 3",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.54),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 0.54),
                    NormalizedRect(x: 0, y: 0.54, w: 1.0 / 3.0, h: 0.46),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.54, w: 1.0 / 3.0, h: 0.46),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.54, w: 1.0 / 3.0, h: 0.46),
                ]
            )
            let heroBottom = NamedTemplate(
                name: "Hero Unten",
                rects: [
                    NormalizedRect(x: 0, y: 0.42, w: 0.64, h: 0.58),
                    NormalizedRect(x: 0, y: 0, w: 1.0 / 3.0, h: 0.42),
                    NormalizedRect(x: 1.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.42),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.42),
                    NormalizedRect(x: 0.64, y: 0.42, w: 0.36, h: 0.58),
                ]
            )
            return [topHeroThreeBottom, leftHeroStack, centerBand, twoPlusThree, heroBottom]

        case 6:
            let topHeroBento = NamedTemplate(
                name: "Hero + 5",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 2.0 / 3.0, h: 0.56),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.28),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.28, w: 1.0 / 3.0, h: 0.28),
                    NormalizedRect(x: 0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                ]
            )
            let balanced2x3 = NamedTemplate(
                name: "2×3 Raster",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 1.0 / 3.0),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 1.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                    NormalizedRect(x: 0.50, y: 1.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 2.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                    NormalizedRect(x: 0.50, y: 2.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                ]
            )
            let balanced3x2 = NamedTemplate(
                name: "3×2 Raster",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0 / 3.0, h: 0.50),
                    NormalizedRect(x: 1.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.50),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.50),
                    NormalizedRect(x: 0, y: 0.50, w: 1.0 / 3.0, h: 0.50),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.50, w: 1.0 / 3.0, h: 0.50),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.50, w: 1.0 / 3.0, h: 0.50),
                ]
            )
            let centerPano = NamedTemplate(
                name: "Mitte Panorama",
                rects: [
                    NormalizedRect(x: 0, y: 0.30, w: 1.0, h: 0.36),
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.30),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 0.30),
                    NormalizedRect(x: 0, y: 0.66, w: 1.0 / 3.0, h: 0.34),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.66, w: 1.0 / 3.0, h: 0.34),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.66, w: 1.0 / 3.0, h: 0.34),
                ]
            )
            let heroBottomRight = NamedTemplate(
                name: "Hero Unten",
                rects: [
                    NormalizedRect(x: 0, y: 0.36, w: 2.0 / 3.0, h: 0.64),
                    NormalizedRect(x: 0, y: 0, w: 1.0 / 3.0, h: 0.36),
                    NormalizedRect(x: 1.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.36),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.36),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.36, w: 1.0 / 3.0, h: 0.32),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.68, w: 1.0 / 3.0, h: 0.32),
                ]
            )
            return [topHeroBento, balanced2x3, balanced3x2, centerPano, heroBottomRight]

        case 7:
            let signature7 = NamedTemplate(
                name: "Signature",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.60, h: 0.46),
                    NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 0.23),
                    NormalizedRect(x: 0.60, y: 0.23, w: 0.40, h: 0.23),
                    NormalizedRect(x: 0, y: 0.46, w: 0.42, h: 0.27),
                    NormalizedRect(x: 0.42, y: 0.46, w: 0.58, h: 0.27),
                    NormalizedRect(x: 0, y: 0.73, w: 0.58, h: 0.27),
                    NormalizedRect(x: 0.58, y: 0.73, w: 0.42, h: 0.27),
                ]
            )
            let editorial7 = NamedTemplate(
                name: "Editorial",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 2.0 / 3.0, h: 0.38),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.38),
                    NormalizedRect(x: 0, y: 0.38, w: 1.0 / 3.0, h: 0.31),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.38, w: 1.0 / 3.0, h: 0.31),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.38, w: 1.0 / 3.0, h: 0.31),
                    NormalizedRect(x: 0, y: 0.69, w: 0.45, h: 0.31),
                    NormalizedRect(x: 0.45, y: 0.69, w: 0.55, h: 0.31),
                ]
            )
            let centerBand7 = NamedTemplate(
                name: "Mitte Fokus",
                rects: [
                    NormalizedRect(x: 0, y: 0.30, w: 1.0, h: 0.40),
                    NormalizedRect(x: 0, y: 0, w: 1.0 / 3.0, h: 0.30),
                    NormalizedRect(x: 1.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.30),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.30),
                    NormalizedRect(x: 0, y: 0.70, w: 1.0 / 3.0, h: 0.30),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.70, w: 1.0 / 3.0, h: 0.30),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.70, w: 1.0 / 3.0, h: 0.30),
                ]
            )
            let leftFocus7 = NamedTemplate(
                name: "Links Fokus",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.64),
                    NormalizedRect(x: 0.50, y: 0, w: 0.25, h: 0.32),
                    NormalizedRect(x: 0.75, y: 0, w: 0.25, h: 0.32),
                    NormalizedRect(x: 0.50, y: 0.32, w: 0.25, h: 0.32),
                    NormalizedRect(x: 0.75, y: 0.32, w: 0.25, h: 0.32),
                    NormalizedRect(x: 0, y: 0.64, w: 0.50, h: 0.36),
                    NormalizedRect(x: 0.50, y: 0.64, w: 0.50, h: 0.36),
                ]
            )
            return [signature7, editorial7, centerBand7, leftFocus7]

        case 8:
            let signature8 = NamedTemplate(
                name: "Signature",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.60, h: 0.44),
                    NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 0.22),
                    NormalizedRect(x: 0.60, y: 0.22, w: 0.40, h: 0.22),
                    NormalizedRect(x: 0, y: 0.44, w: 1.0 / 3.0, h: 0.28),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.44, w: 1.0 / 3.0, h: 0.28),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.44, w: 1.0 / 3.0, h: 0.28),
                    NormalizedRect(x: 0, y: 0.72, w: 0.55, h: 0.28),
                    NormalizedRect(x: 0.55, y: 0.72, w: 0.45, h: 0.28),
                ]
            )
            let rhythmRows8 = NamedTemplate(
                name: "Rhythmus",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.58, h: 0.25),
                    NormalizedRect(x: 0.58, y: 0, w: 0.42, h: 0.25),
                    NormalizedRect(x: 0, y: 0.25, w: 0.42, h: 0.25),
                    NormalizedRect(x: 0.42, y: 0.25, w: 0.58, h: 0.25),
                    NormalizedRect(x: 0, y: 0.50, w: 0.58, h: 0.25),
                    NormalizedRect(x: 0.58, y: 0.50, w: 0.42, h: 0.25),
                    NormalizedRect(x: 0, y: 0.75, w: 0.42, h: 0.25),
                    NormalizedRect(x: 0.42, y: 0.75, w: 0.58, h: 0.25),
                ]
            )
            let doubleHero8 = NamedTemplate(
                name: "Doppel-Hero",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.46),
                    NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 0.46),
                    NormalizedRect(x: 0, y: 0.46, w: 1.0 / 3.0, h: 0.27),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.46, w: 1.0 / 3.0, h: 0.27),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.46, w: 1.0 / 3.0, h: 0.27),
                    NormalizedRect(x: 0, y: 0.73, w: 1.0 / 3.0, h: 0.27),
                    NormalizedRect(x: 1.0 / 3.0, y: 0.73, w: 1.0 / 3.0, h: 0.27),
                    NormalizedRect(x: 2.0 / 3.0, y: 0.73, w: 1.0 / 3.0, h: 0.27),
                ]
            )
            let grid8 = NamedTemplate(
                name: canvasAspect >= 1.15 ? "4×2 Raster" : "2×4 Raster",
                rects: canvasAspect >= 1.15
                    ? (0..<8).map { idx in
                        NormalizedRect(x: CGFloat(idx % 4) * 0.25, y: CGFloat(idx / 4) * 0.50, w: 0.25, h: 0.50)
                    }
                    : (0..<8).map { idx in
                        NormalizedRect(x: CGFloat(idx % 2) * 0.50, y: CGFloat(idx / 2) * 0.25, w: 0.50, h: 0.25)
                    }
            )
            return [signature8, rhythmRows8, doubleHero8, grid8]

        default: // 9
            let signature9 = NamedTemplate(
                name: "Signature",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 0.56, h: 0.46),
                    NormalizedRect(x: 0.56, y: 0, w: 0.22, h: 0.23),
                    NormalizedRect(x: 0.78, y: 0, w: 0.22, h: 0.23),
                    NormalizedRect(x: 0.56, y: 0.23, w: 0.22, h: 0.23),
                    NormalizedRect(x: 0.78, y: 0.23, w: 0.22, h: 0.23),
                    NormalizedRect(x: 0, y: 0.46, w: 0.44, h: 0.27),
                    NormalizedRect(x: 0.44, y: 0.46, w: 0.56, h: 0.27),
                    NormalizedRect(x: 0, y: 0.73, w: 0.56, h: 0.27),
                    NormalizedRect(x: 0.56, y: 0.73, w: 0.44, h: 0.27),
                ]
            )
            let grid3x3 = NamedTemplate(
                name: "3×3 Raster",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 1.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 1.0 / 3.0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 1.0 / 3.0, y: 1.0 / 3.0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 2.0 / 3.0, y: 1.0 / 3.0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 0, y: 2.0 / 3.0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 1.0 / 3.0, y: 2.0 / 3.0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                    NormalizedRect(x: 2.0 / 3.0, y: 2.0 / 3.0, w: 1.0 / 3.0, h: 1.0 / 3.0),
                ]
            )
            let heroBanner9 = NamedTemplate(
                name: "Hero Banner",
                rects: [
                    NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.40),
                    NormalizedRect(x: 0, y: 0.40, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0.25, y: 0.40, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0.50, y: 0.40, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0.75, y: 0.40, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0, y: 0.70, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0.25, y: 0.70, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0.50, y: 0.70, w: 0.25, h: 0.30),
                    NormalizedRect(x: 0.75, y: 0.70, w: 0.25, h: 0.30),
                ]
            )
            let mosaicBand9 = NamedTemplate(
                name: "Mosaik-Band",
                rects: [
                    NormalizedRect(x: 0, y: 0.28, w: 1.0, h: 0.44),
                    NormalizedRect(x: 0, y: 0, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0.25, y: 0, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0.50, y: 0, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0.75, y: 0, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0, y: 0.72, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0.25, y: 0.72, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0.50, y: 0.72, w: 0.25, h: 0.28),
                    NormalizedRect(x: 0.75, y: 0.72, w: 0.25, h: 0.28),
                ]
            )
            return [signature9, grid3x3, heroBanner9, mosaicBand9]
        }
    }
}
