import Foundation
import CoreGraphics
import CoreImage
#if canImport(Vision)
import Vision
#endif

/// Plattformneutrale lokale Bildanalyse für das Bento- & Instagram-Studio:
/// Dominante Farbpalette, adaptives Theme, Saliency-Fokuspunkt und Vordergrund-Tiefenmaske.
enum BentoVisualAnalyzer {

    // MARK: - Farbextraktion & Adaptives Theme

    /// Extrahiert bis zu `count` dominante, visuell unterscheidbare Farben aus einem `CGImage`.
    static func extractPalette(from image: CGImage, count: Int = 5) -> [BentoRGB] {
        let targetCount = max(1, min(8, count))
        let sampleSize = 48
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)

        guard let ctx = CGContext(
            data: &pixels,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: sampleSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return []
        }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        struct ColorSample {
            let r: Double
            let g: Double
            let b: Double
            let weight: Double
        }

        var samples: [ColorSample] = []
        samples.reserveCapacity(sampleSize * sampleSize)

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255.0
            let g = Double(pixels[i + 1]) / 255.0
            let b = Double(pixels[i + 2]) / 255.0
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let sat = maxC > 0 ? (maxC - minC) / maxC : 0
            // Leicht höheres Gewicht für farbige Pixel, ohne graue Flächen ganz zu verlieren
            let weight = 0.65 + sat * 1.1
            samples.append(ColorSample(r: r, g: g, b: b, weight: weight))
        }

        guard !samples.isEmpty else { return [] }

        // Deterministische Initialisierung über Helligkeits-Quantile
        let sortedByLuma = samples.sorted {
            luminance(r: $0.r, g: $0.g, b: $0.b) < luminance(r: $1.r, g: $1.g, b: $1.b)
        }
        var centroids: [(r: Double, g: Double, b: Double)] = (0..<targetCount).map { idx in
            let pos = Int(Double(idx + 1) / Double(targetCount + 1) * Double(sortedByLuma.count - 1))
            let s = sortedByLuma[max(0, min(sortedByLuma.count - 1, pos))]
            return (s.r, s.g, s.b)
        }

        var clusterWeights = [Double](repeating: 0, count: targetCount)

        for _ in 0..<8 {
            var sumR = [Double](repeating: 0, count: targetCount)
            var sumG = [Double](repeating: 0, count: targetCount)
            var sumB = [Double](repeating: 0, count: targetCount)
            var sumW = [Double](repeating: 0, count: targetCount)

            for s in samples {
                var bestIdx = 0
                var bestDist = Double.greatestFiniteMagnitude
                for (cIdx, c) in centroids.enumerated() {
                    let dr = s.r - c.r
                    let dg = s.g - c.g
                    let db = s.b - c.b
                    let d = dr * dr + dg * dg + db * db
                    if d < bestDist {
                        bestDist = d
                        bestIdx = cIdx
                    }
                }
                sumR[bestIdx] += s.r * s.weight
                sumG[bestIdx] += s.g * s.weight
                sumB[bestIdx] += s.b * s.weight
                sumW[bestIdx] += s.weight
            }

            clusterWeights = sumW
            for cIdx in 0..<targetCount where sumW[cIdx] > 0.0001 {
                centroids[cIdx] = (
                    r: sumR[cIdx] / sumW[cIdx],
                    g: sumG[cIdx] / sumW[cIdx],
                    b: sumB[cIdx] / sumW[cIdx]
                )
            }
        }

        // Nach Gewicht sortieren und zu ähnliche Farben deduplizieren
        let ranked = zip(centroids, clusterWeights)
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }

        var distinct: [BentoRGB] = []
        for (c, _) in ranked {
            let candidate = BentoRGB(
                r: min(1, max(0, c.r)),
                g: min(1, max(0, c.g)),
                b: min(1, max(0, c.b))
            )
            let tooClose = distinct.contains { existing in
                let dr = existing.r - candidate.r
                let dg = existing.g - candidate.g
                let db = existing.b - candidate.b
                return (dr * dr + dg * dg + db * db) < 0.012
            }
            if !tooClose || distinct.isEmpty {
                distinct.append(candidate)
            }
        }

        // Falls weniger unterscheidbare Cluster übrig blieben, mit harmonischen Abstufungen auffüllen
        while distinct.count < targetCount, let seed = distinct.first {
            let step = Double(distinct.count) * 0.14
            let shifted = BentoRGB(
                r: min(0.95, max(0.08, seed.r + (distinct.count.isMultiple(of: 2) ? step : -step))),
                g: min(0.95, max(0.08, seed.g + (distinct.count.isMultiple(of: 2) ? step * 0.8 : -step * 0.8))),
                b: min(0.95, max(0.08, seed.b + (distinct.count.isMultiple(of: 2) ? step * 0.6 : -step * 0.6)))
            )
            distinct.append(shifted)
        }

        // Für eine ruhige Farbkarte von dunkel nach hell sortieren
        return Array(distinct.prefix(targetCount)).sorted {
            luminance(r: $0.r, g: $0.g, b: $0.b) < luminance(r: $1.r, g: $1.g, b: $1.b)
        }
    }

    /// Erzeugt ein harmonisches, kontrastgeprüftes Theme („Aus Fotos“) aus den dominanten Bildfarben.
    static func adaptiveThemePalette(from image: CGImage) -> BentoAdaptivePalette {
        let palette = extractPalette(from: image, count: 5)
        let avgLuma = palette.isEmpty ? 0.5 : palette.reduce(0.0) { $0 + luminance(r: $1.r, g: $1.g, b: $1.b) } / Double(palette.count)
        return adaptiveThemePalette(from: image, palette: palette, forceDark: avgLuma < 0.34)
    }

    /// Erzeugt gezielt entweder eine helle oder dunkle foto-adaptive Galerie-Palette.
    static func adaptiveThemePalette(from image: CGImage, forceDark: Bool) -> BentoAdaptivePalette {
        let palette = extractPalette(from: image, count: 5)
        return adaptiveThemePalette(from: image, palette: palette, forceDark: forceDark)
    }

    private static func adaptiveThemePalette(
        from image: CGImage,
        palette: [BentoRGB],
        forceDark: Bool
    ) -> BentoAdaptivePalette {
        guard !palette.isEmpty else {
            let fallbackTheme: BentoCollageTheme = forceDark ? .cinema : .editorial
            return BentoAdaptivePalette(
                background: fallbackTheme.backgroundRGB,
                title: fallbackTheme.titleRGB,
                meta: fallbackTheme.metaRGB,
                accent: fallbackTheme.accentRGB
            )
        }

        let dominant = palette[palette.count / 2]

        // Lebendigste Farbe für Akzent suchen
        let vivid = palette.max { a, b in
            chroma(a) < chroma(b)
        } ?? dominant

        if forceDark {
            // Dunkle, stimmungsvolle Galerie-Basis mit leichter Tönung aus dem Foto
            let bg = BentoRGB(
                r: 0.058 + dominant.r * 0.085,
                g: 0.060 + dominant.g * 0.085,
                b: 0.068 + dominant.b * 0.095
            )
            let title = BentoRGB(r: 0.955, g: 0.948, b: 0.932)
            let meta = BentoRGB(r: 0.700, g: 0.705, b: 0.720)
            let accent = BentoRGB(
                r: max(vivid.r, 0.56),
                g: max(vivid.g, 0.44),
                b: max(vivid.b, 0.36)
            )
            return BentoAdaptivePalette(background: bg, title: title, meta: meta, accent: accent)
        } else {
            // Warmes/helles Galerie-Papier mit ganz subtiler Tönung aus dem Foto
            let bg = BentoRGB(
                r: 0.915 + dominant.r * 0.065,
                g: 0.910 + dominant.g * 0.065,
                b: 0.900 + dominant.b * 0.065
            )
            let title = BentoRGB(r: 0.105, g: 0.105, b: 0.112)
            let meta = BentoRGB(r: 0.365, g: 0.360, b: 0.355)
            let accent = BentoRGB(
                r: min(0.84, max(0.18, vivid.r * 0.88)),
                g: min(0.80, max(0.18, vivid.g * 0.88)),
                b: min(0.82, max(0.18, vivid.b * 0.88))
            )
            return BentoAdaptivePalette(background: bg, title: title, meta: meta, accent: accent)
        }
    }

    // MARK: - Vision Saliency & Vordergrund-Tiefe

    /// Ermittelt den normalisierten Motivschwerpunkt in Top-Left-Koordinaten `(0...1, 0...1)`.
    static func computeSaliencyCenter(for image: CGImage) -> CGPoint {
        #if canImport(Vision)
        let scaled = downsampleForVision(image: image, maxDimension: 512) ?? image
        let request = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: scaled, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            if let observation = request.results?.first as? VNSaliencyImageObservation,
               let objects = observation.salientObjects,
               !objects.isEmpty {
                // Fläche + Konfidenz gewichtet mitteln; Vision-Y ist bottom-up!
                var sumX: CGFloat = 0
                var sumY: CGFloat = 0
                var totalWeight: CGFloat = 0
                for obj in objects {
                    let box = obj.boundingBox
                    let weight = max(0.05, CGFloat(obj.confidence) * box.width * box.height)
                    sumX += box.midX * weight
                    sumY += (1.0 - box.midY) * weight
                    totalWeight += weight
                }
                if totalWeight > 0.001 {
                    return CGPoint(
                        x: min(0.9, max(0.1, sumX / totalWeight)),
                        y: min(0.9, max(0.1, sumY / totalWeight))
                    )
                }
            }
        } catch {
            // Ruhiger Fallback auf Bildmitte
        }
        #endif
        return CGPoint(x: 0.5, y: 0.5)
    }

    /// Erstellt eine weiche Vordergrund-Instanzmaske für Depth-Typography (Titel hinter dem Motiv).
    static func generateForegroundMask(for image: CGImage) -> CGImage? {
        #if canImport(Vision)
        if #available(macOS 14.0, iOS 17.0, *) {
            let scaled = downsampleForVision(image: image, maxDimension: 960) ?? image
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: scaled, orientation: .up, options: [:])
            do {
                try handler.perform([request])
                guard let result = request.results?.first,
                      !result.allInstances.isEmpty else {
                    return nil
                }
                let maskBuffer = try result.generateScaledMaskForImage(
                    forInstances: result.allInstances,
                    from: handler
                )
                let ciMask = CIImage(cvPixelBuffer: maskBuffer)
                let context = CIContext(options: [.useSoftwareRenderer: false])
                guard let maskCG = context.createCGImage(ciMask, from: ciMask.extent) else {
                    return nil
                }
                // Sicherstellen, dass die Maske sinnvoll zwischen 6 % und 84 % des Bildes abdeckt,
                // damit der Magazin-Titel nicht komplett unsichtbar wird oder gar nichts verdeckt.
                let coverage = estimateMaskCoverage(maskCG)
                guard coverage >= 0.06 && coverage <= 0.84 else {
                    return nil
                }
                return maskCG
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - Private Helpers

    static func hexString(for rgb: BentoRGB) -> String {
        let r = max(0, min(255, Int(round(rgb.r * 255))))
        let g = max(0, min(255, Int(round(rgb.g * 255))))
        let b = max(0, min(255, Int(round(rgb.b * 255))))
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private static func luminance(r: Double, g: Double, b: Double) -> Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func chroma(_ rgb: BentoRGB) -> Double {
        max(rgb.r, max(rgb.g, rgb.b)) - min(rgb.r, min(rgb.g, rgb.b))
    }

    private static func downsampleForVision(image: CGImage, maxDimension: Int) -> CGImage? {
        let maxSide = max(image.width, image.height)
        guard maxSide > maxDimension, maxSide > 0 else { return image }
        let scale = CGFloat(maxDimension) / CGFloat(maxSide)
        let w = max(16, Int(round(CGFloat(image.width) * scale)))
        let h = max(16, Int(round(CGFloat(image.height) * scale)))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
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
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func estimateMaskCoverage(_ mask: CGImage) -> Double {
        let size = 32
        let graySpace = CGColorSpaceCreateDeviceGray()
        var bytes = [UInt8](repeating: 0, count: size * size)
        guard let ctx = CGContext(
            data: &bytes,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0.5
        }
        ctx.draw(mask, in: CGRect(x: 0, y: 0, width: size, height: size))
        let foregroundCount = bytes.filter { $0 > 128 }.count
        return Double(foregroundCount) / Double(bytes.count)
    }
}
