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

    static func variantCount(for photoCount: Int) -> Int {
        let clamped = max(1, min(BentoCollageLimits.maxPhotos, photoCount))
        return templates(for: clamped, canvasAspect: 1.0).count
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
        let chosen = variants[safeVariant]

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
    ) -> [[NormalizedRect]] {
        let preferVerticalSplit = canvasAspect >= 1.15 || (heroAspect ?? 1.0) < 0.9

        switch count {
        case 1:
            let full = [NormalizedRect(x: 0, y: 0, w: 1, h: 1)]
            let insetCentered = [NormalizedRect(x: 0.08, y: 0.08, w: 0.84, h: 0.84)]
            return [full, insetCentered]

        case 2:
            let heroLeft = [
                NormalizedRect(x: 0, y: 0, w: 0.60, h: 1.0),
                NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 1.0),
            ]
            let heroTop = [
                NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.60),
                NormalizedRect(x: 0, y: 0.60, w: 1.0, h: 0.40),
            ]
            let balanced = [
                NormalizedRect(x: 0, y: 0, w: 0.50, h: 1.0),
                NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 1.0),
            ]
            return preferVerticalSplit ? [heroLeft, heroTop, balanced] : [heroTop, heroLeft, balanced]

        case 3:
            let heroLeft = [
                NormalizedRect(x: 0, y: 0, w: 0.60, h: 1.0),
                NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 0.50),
                NormalizedRect(x: 0.60, y: 0.50, w: 0.40, h: 0.50),
            ]
            let heroTop = [
                NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.58),
                NormalizedRect(x: 0, y: 0.58, w: 0.50, h: 0.42),
                NormalizedRect(x: 0.50, y: 0.58, w: 0.50, h: 0.42),
            ]
            return preferVerticalSplit ? [heroLeft, heroTop] : [heroTop, heroLeft]

        case 4:
            let bentoSplit = [
                NormalizedRect(x: 0, y: 0, w: 0.62, h: 0.52),
                NormalizedRect(x: 0.62, y: 0, w: 0.38, h: 0.52),
                NormalizedRect(x: 0, y: 0.52, w: 0.38, h: 0.48),
                NormalizedRect(x: 0.38, y: 0.52, w: 0.62, h: 0.48),
            ]
            let heroTop = [
                NormalizedRect(x: 0, y: 0, w: 1.0, h: 0.56),
                NormalizedRect(x: 0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                NormalizedRect(x: 1.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                NormalizedRect(x: 2.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
            ]
            let uniform2x2 = [
                NormalizedRect(x: 0, y: 0, w: 0.50, h: 0.50),
                NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 0.50),
                NormalizedRect(x: 0, y: 0.50, w: 0.50, h: 0.50),
                NormalizedRect(x: 0.50, y: 0.50, w: 0.50, h: 0.50),
            ]
            return [bentoSplit, heroTop, uniform2x2]

        case 5:
            let topHeroThreeBottom = [
                NormalizedRect(x: 0, y: 0, w: 0.62, h: 0.56),
                NormalizedRect(x: 0.62, y: 0, w: 0.38, h: 0.56),
                NormalizedRect(x: 0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                NormalizedRect(x: 1.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                NormalizedRect(x: 2.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
            ]
            let leftHeroStack = [
                NormalizedRect(x: 0, y: 0, w: 0.54, h: 0.62),
                NormalizedRect(x: 0.54, y: 0, w: 0.46, h: 1.0 / 3.0),
                NormalizedRect(x: 0.54, y: 1.0 / 3.0, w: 0.46, h: 1.0 / 3.0),
                NormalizedRect(x: 0, y: 0.62, w: 0.54, h: 0.38),
                NormalizedRect(x: 0.54, y: 2.0 / 3.0, w: 0.46, h: 1.0 / 3.0),
            ]
            return [topHeroThreeBottom, leftHeroStack]

        case 6:
            let topHeroBento = [
                NormalizedRect(x: 0, y: 0, w: 2.0 / 3.0, h: 0.56),
                NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.28),
                NormalizedRect(x: 2.0 / 3.0, y: 0.28, w: 1.0 / 3.0, h: 0.28),
                NormalizedRect(x: 0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                NormalizedRect(x: 1.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
                NormalizedRect(x: 2.0 / 3.0, y: 0.56, w: 1.0 / 3.0, h: 0.44),
            ]
            let balancedGrid = [
                NormalizedRect(x: 0, y: 0, w: 0.50, h: 1.0 / 3.0),
                NormalizedRect(x: 0.50, y: 0, w: 0.50, h: 1.0 / 3.0),
                NormalizedRect(x: 0, y: 1.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                NormalizedRect(x: 0.50, y: 1.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                NormalizedRect(x: 0, y: 2.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
                NormalizedRect(x: 0.50, y: 2.0 / 3.0, w: 0.50, h: 1.0 / 3.0),
            ]
            return [topHeroBento, balancedGrid]

        case 7:
            // Klassisches 7-Bilder-Bento: Hero links oben + 2 rechts gestapelt, darunter 2 asymmetrische Reihen
            let signature7 = [
                NormalizedRect(x: 0, y: 0, w: 0.60, h: 0.46),
                NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 0.23),
                NormalizedRect(x: 0.60, y: 0.23, w: 0.40, h: 0.23),
                NormalizedRect(x: 0, y: 0.46, w: 0.42, h: 0.27),
                NormalizedRect(x: 0.42, y: 0.46, w: 0.58, h: 0.27),
                NormalizedRect(x: 0, y: 0.73, w: 0.58, h: 0.27),
                NormalizedRect(x: 0.58, y: 0.73, w: 0.42, h: 0.27),
            ]
            let editorial7 = [
                NormalizedRect(x: 0, y: 0, w: 2.0 / 3.0, h: 0.38),
                NormalizedRect(x: 2.0 / 3.0, y: 0, w: 1.0 / 3.0, h: 0.38),
                NormalizedRect(x: 0, y: 0.38, w: 1.0 / 3.0, h: 0.31),
                NormalizedRect(x: 1.0 / 3.0, y: 0.38, w: 1.0 / 3.0, h: 0.31),
                NormalizedRect(x: 2.0 / 3.0, y: 0.38, w: 1.0 / 3.0, h: 0.31),
                NormalizedRect(x: 0, y: 0.69, w: 0.45, h: 0.31),
                NormalizedRect(x: 0.45, y: 0.69, w: 0.55, h: 0.31),
            ]
            return [signature7, editorial7]

        case 8:
            let signature8 = [
                NormalizedRect(x: 0, y: 0, w: 0.60, h: 0.44),
                NormalizedRect(x: 0.60, y: 0, w: 0.40, h: 0.22),
                NormalizedRect(x: 0.60, y: 0.22, w: 0.40, h: 0.22),
                NormalizedRect(x: 0, y: 0.44, w: 1.0 / 3.0, h: 0.28),
                NormalizedRect(x: 1.0 / 3.0, y: 0.44, w: 1.0 / 3.0, h: 0.28),
                NormalizedRect(x: 2.0 / 3.0, y: 0.44, w: 1.0 / 3.0, h: 0.28),
                NormalizedRect(x: 0, y: 0.72, w: 0.55, h: 0.28),
                NormalizedRect(x: 0.55, y: 0.72, w: 0.45, h: 0.28),
            ]
            let rhythmRows8 = [
                NormalizedRect(x: 0, y: 0, w: 0.58, h: 0.25),
                NormalizedRect(x: 0.58, y: 0, w: 0.42, h: 0.25),
                NormalizedRect(x: 0, y: 0.25, w: 0.42, h: 0.25),
                NormalizedRect(x: 0.42, y: 0.25, w: 0.58, h: 0.25),
                NormalizedRect(x: 0, y: 0.50, w: 0.58, h: 0.25),
                NormalizedRect(x: 0.58, y: 0.50, w: 0.42, h: 0.25),
                NormalizedRect(x: 0, y: 0.75, w: 0.42, h: 0.25),
                NormalizedRect(x: 0.42, y: 0.75, w: 0.58, h: 0.25),
            ]
            return [signature8, rhythmRows8]

        default: // 9
            // Hero links oben + 2x2 Block rechts, darunter 2 asymmetrische Reihen
            let signature9 = [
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
            let grid3x3 = [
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
            let heroBanner9 = [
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
            return [signature9, grid3x3, heroBanner9]
        }
    }
}
