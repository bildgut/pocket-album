import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// Speicherschonender Thumbnail-Lader für die iMessage-Extension (`PocketAlbumMessages`).
///
/// Dekodiert Thumbnails über `CGImageSourceCreateThumbnailAtIndex` direkt auf die Zielpixel
/// des Rasters (kein Vollbild-Decode im Speicher) und begrenzt den RAM-Cache strikt auf
/// 24 MB (`totalCostLimit = 24 * 1024 * 1024`).
final class MessagesThumbnailLoader: @unchecked Sendable {
    typealias DataFetcher = @Sendable (_ assetId: String) async throws -> Data

    static let defaultMemoryCostLimit = 24 * 1024 * 1024

    private let cache: NSCache<NSString, UIImage>
    private let placeholderCache: NSCache<NSString, UIImage>
    private let fetcher: DataFetcher?
    private var memoryWarningObserver: NSObjectProtocol?

    var memoryCostLimit: Int {
        cache.totalCostLimit
    }

    init(
        memoryCostLimit: Int = defaultMemoryCostLimit,
        fetcher: DataFetcher? = nil
    ) {
        let imageCache = NSCache<NSString, UIImage>()
        imageCache.totalCostLimit = memoryCostLimit
        self.cache = imageCache

        let thumbhashCache = NSCache<NSString, UIImage>()
        thumbhashCache.countLimit = 400
        self.placeholderCache = thumbhashCache

        self.fetcher = fetcher
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearCache()
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func cachedImage(for assetId: String, maxPixelSize: Int) -> UIImage? {
        cache.object(forKey: Self.cacheKey(assetId: assetId, maxPixelSize: maxPixelSize))
    }

    func storeImage(_ image: UIImage, for assetId: String, maxPixelSize: Int) {
        let cost = Self.estimatedByteCost(of: image)
        cache.setObject(image, forKey: Self.cacheKey(assetId: assetId, maxPixelSize: maxPixelSize), cost: cost)
    }

    func clearCache() {
        cache.removeAllObjects()
        placeholderCache.removeAllObjects()
    }

    /// Lädt (falls nötig) die Rohdaten des Thumbnails, skaliert per ImageIO auf maximal
    /// `maxPixelSize` herunter und speichert das Ergebnis im 24-MB-`NSCache`.
    func thumbnail(
        for assetId: String,
        maxPixelSize: Int,
        fetcher overrideFetcher: DataFetcher? = nil
    ) async -> UIImage? {
        if let cached = cachedImage(for: assetId, maxPixelSize: maxPixelSize) {
            return cached
        }
        guard let activeFetcher = overrideFetcher ?? self.fetcher,
              let data = try? await activeFetcher(assetId),
              !Task.isCancelled else {
            return nil
        }

        let targetPixels = max(1, maxPixelSize)
        let image = await Task.detached(priority: .utility) {
            Self.downsample(data: data, maxPixelSize: targetPixels)
        }.value

        guard !Task.isCancelled, let image else { return nil }
        storeImage(image, for: assetId, maxPixelSize: maxPixelSize)
        return image
    }

    /// Dekodiert Bilddaten per ImageIO (`CGImageSourceCreateThumbnailAtIndex`) ohne
    /// Zwischen-Bitmap in voller Auflösung.
    static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        let clampedPixels = max(1, maxPixelSize)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedPixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Schneller, abhängigkeitsfreier Platzhalter aus der DC-Grundfarbe eines ThumbHash.
    func placeholder(for thumbhash: String?) -> UIImage? {
        guard let thumbhash, !thumbhash.isEmpty else { return nil }
        let key = thumbhash as NSString
        if let cached = placeholderCache.object(forKey: key) {
            return cached
        }
        guard let image = Self.decodeThumbhashDC(base64: thumbhash) else {
            return nil
        }
        placeholderCache.setObject(image, forKey: key)
        return image
    }

    static func decodeThumbhashDC(base64: String) -> UIImage? {
        guard let data = Data(base64Encoded: base64), data.count >= 5 else { return nil }
        let header = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16)
        let l = Double(header & 63) / 63.0
        let p = Double((header >> 6) & 63) / 63.0 - 0.5
        let q = Double((header >> 12) & 63) / 63.0 - 0.5

        let r = max(0, min(1, l + 0.6774 * p + 0.7326 * q))
        let g = max(0, min(1, l - 0.1575 * p - 0.4683 * q))
        let b = max(0, min(1, l - 0.9523 * p + 0.6553 * q))

        let side = 8
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let fillColor = CGColor(colorSpace: colorSpace, components: [r, g, b, 1.0]) else {
            return nil
        }
        ctx.setFillColor(fillColor)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        guard let cgImage = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func estimatedByteCost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.width * cgImage.height * 4)
        }
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height * 4)
    }

    private static func cacheKey(assetId: String, maxPixelSize: Int) -> NSString {
        "\(assetId)-\(max(1, maxPixelSize))" as NSString
    }
}
