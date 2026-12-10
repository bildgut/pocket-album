import CoreGraphics
import Foundation

// MARK: - EditorialSwatch

/// Extrahierte Leitfarbe im Display-P3-Raum (Komponenten `0...1`).
public struct EditorialSwatch: Codable, Hashable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = min(1.0, max(0.0, r))
        self.g = min(1.0, max(0.0, g))
        self.b = min(1.0, max(0.0, b))
    }

    public var luminance: Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}

// MARK: - ImagePaletteExtractor

/// Extrahiert deterministisch dominante Farbtöne aus einem `CGImage` im Display-P3-Farbraum
/// für Editorial-Swatches (ohne Zufallszahlen, ohne AppKit).
public enum ImagePaletteExtractor {

    private struct RGBPixel {
        var r: Double
        var g: Double
        var b: Double
    }

    private struct ClusterResult {
        var color: RGBPixel
        var count: Int
    }

    /// Extrahiert bis zu `count` (Standard 5) distinkte Leitfarben aus dem Bild.
    public static func extractSwatches(from cgImage: CGImage, count: Int = 5) -> [EditorialSwatch] {
        guard count > 0 else { return [] }
        let targetCount = min(max(1, count), 8)

        let pixels = samplePixelsDisplayP3(from: cgImage, maxDimension: 48)
        guard !pixels.isEmpty else { return [] }

        let centroids = initialCentroidsFarthestPoint(from: pixels, k: targetCount)
        let clusters = runDeterministicKMeans(pixels: pixels, initialCentroids: centroids, iterations: 12)
        let distinct = deduplicateClusters(clusters, minDistanceSquared: 0.0045)

        return distinct
            .prefix(targetCount)
            .sorted { lhs, rhs in
                let lLum = 0.2126 * lhs.color.r + 0.7152 * lhs.color.g + 0.0722 * lhs.color.b
                let rLum = 0.2126 * rhs.color.r + 0.7152 * rhs.color.g + 0.0722 * rhs.color.b
                if abs(lLum - rLum) > 0.01 {
                    return lLum < rLum
                }
                return hueScore(lhs.color) < hueScore(rhs.color)
            }
            .map { EditorialSwatch(r: $0.color.r, g: $0.color.g, b: $0.color.b) }
    }

    // MARK: - Downsampling

    private static func samplePixelsDisplayP3(from cgImage: CGImage, maxDimension: Int) -> [RGBPixel] {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return [] }

        let scale = min(1.0, Double(maxDimension) / Double(max(srcW, srcH)))
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        var buffer = [UInt8](repeating: 0, count: dstW * dstH * 4)

        let rendered: Bool = buffer.withUnsafeMutableBytes { rawPtr in
            guard let baseAddress = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: dstW,
                      height: dstH,
                      bitsPerComponent: 8,
                      bytesPerRow: dstW * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else { return false }

            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return true
        }
        guard rendered else { return [] }

        var pixels: [RGBPixel] = []
        pixels.reserveCapacity(dstW * dstH)

        for i in stride(from: 0, to: buffer.count, by: 4) {
            let alpha = Double(buffer[i + 3]) / 255.0
            guard alpha > 0.1 else { continue }
            let r = min(1.0, Double(buffer[i]) / 255.0 / alpha)
            let g = min(1.0, Double(buffer[i + 1]) / 255.0 / alpha)
            let b = min(1.0, Double(buffer[i + 2]) / 255.0 / alpha)
            pixels.append(RGBPixel(r: r, g: g, b: b))
        }
        return pixels
    }

    // MARK: - Deterministic K-Means++ (Farthest-Point Seeding)

    private static func initialCentroidsFarthestPoint(from pixels: [RGBPixel], k: Int) -> [RGBPixel] {
        // Erster Startpunkt: Pixel mit maximaler Distanz zum Bildmittelwert (bricht Gleichförmigkeit deterministisch).
        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        for p in pixels {
            sumR += p.r
            sumG += p.g
            sumB += p.b
        }
        let inv = 1.0 / Double(pixels.count)
        let mean = RGBPixel(r: sumR * inv, g: sumG * inv, b: sumB * inv)

        var firstIndex = 0
        var maxMeanDist = -1.0
        for (idx, p) in pixels.enumerated() {
            let d = squaredDistance(p, mean)
            if d > maxMeanDist {
                maxMeanDist = d
                firstIndex = idx
            }
        }

        var centroids: [RGBPixel] = [pixels[firstIndex]]
        var minDistToCentroids = pixels.map { squaredDistance($0, centroids[0]) }

        while centroids.count < k {
            var bestIdx = 0
            var bestDist = -1.0
            for (idx, d) in minDistToCentroids.enumerated() {
                if d > bestDist {
                    bestDist = d
                    bestIdx = idx
                }
            }
            // Falls keine Distanz > 0 existiert, sind alle verbleibenden Pixel identisch.
            if bestDist <= 1e-7 { break }

            let next = pixels[bestIdx]
            centroids.append(next)
            for idx in pixels.indices {
                let d = squaredDistance(pixels[idx], next)
                if d < minDistToCentroids[idx] {
                    minDistToCentroids[idx] = d
                }
            }
        }

        return centroids
    }

    private static func runDeterministicKMeans(
        pixels: [RGBPixel],
        initialCentroids: [RGBPixel],
        iterations: Int
    ) -> [ClusterResult] {
        var centroids = initialCentroids
        let k = centroids.count
        guard k > 0 else { return [] }

        var counts = [Int](repeating: 0, count: k)

        for _ in 0..<iterations {
            var sumR = [Double](repeating: 0, count: k)
            var sumG = [Double](repeating: 0, count: k)
            var sumB = [Double](repeating: 0, count: k)
            counts = [Int](repeating: 0, count: k)

            for p in pixels {
                var bestCluster = 0
                var bestDist = Double.greatestFiniteMagnitude
                for cIdx in 0..<k {
                    let d = squaredDistance(p, centroids[cIdx])
                    if d < bestDist {
                        bestDist = d
                        bestCluster = cIdx
                    }
                }
                sumR[bestCluster] += p.r
                sumG[bestCluster] += p.g
                sumB[bestCluster] += p.b
                counts[bestCluster] += 1
            }

            var maxShift = 0.0
            for cIdx in 0..<k where counts[cIdx] > 0 {
                let inv = 1.0 / Double(counts[cIdx])
                let updated = RGBPixel(r: sumR[cIdx] * inv, g: sumG[cIdx] * inv, b: sumB[cIdx] * inv)
                maxShift = max(maxShift, squaredDistance(centroids[cIdx], updated))
                centroids[cIdx] = updated
            }
            if maxShift < 1e-6 { break }
        }

        var results: [ClusterResult] = []
        for idx in 0..<k where counts[idx] > 0 {
            results.append(ClusterResult(color: centroids[idx], count: counts[idx]))
        }
        return results
    }

    private static func deduplicateClusters(
        _ clusters: [ClusterResult],
        minDistanceSquared: Double
    ) -> [ClusterResult] {
        let byDominance = clusters.sorted { $0.count > $1.count }
        var kept: [ClusterResult] = []
        for candidate in byDominance {
            let isDuplicate = kept.contains { existing in
                squaredDistance(existing.color, candidate.color) < minDistanceSquared
            }
            if !isDuplicate {
                kept.append(candidate)
            }
        }
        return kept
    }

    private static func squaredDistance(_ a: RGBPixel, _ b: RGBPixel) -> Double {
        let dr = a.r - b.r
        let dg = a.g - b.g
        let db = a.b - b.b
        return dr * dr + dg * dg + db * db
    }

    private static func hueScore(_ p: RGBPixel) -> Double {
        let maxC = max(p.r, max(p.g, p.b))
        let minC = min(p.r, min(p.g, p.b))
        let delta = maxC - minC
        guard delta > 1e-5 else { return 0 }
        var hue: Double
        if maxC == p.r {
            hue = ((p.g - p.b) / delta).truncatingRemainder(dividingBy: 6.0)
        } else if maxC == p.g {
            hue = (p.b - p.r) / delta + 2.0
        } else {
            hue = (p.r - p.g) / delta + 4.0
        }
        if hue < 0 { hue += 6.0 }
        return hue / 6.0
    }
}
