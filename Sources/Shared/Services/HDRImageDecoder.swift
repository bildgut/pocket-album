import CoreGraphics
import Foundation
import ImageIO
import os

// MARK: - HDRImageDecoder

/// Plattformneutrale HDR-Erkennung und -Dekodierung (Gain-Map HEIC/JPEG/AVIF, JXL, HLG, PQ)
/// für macOS und iOS. Unterstützt ab Immich v4.0.0 auch HDR-Previews aus Camera RAWs.
enum HDRImageDecoder {
    static let enabledKey = "viewer.showHDR"
    /// Begrenzt ein gezoomtes HDR-Bitmap (8 Bytes pro Pixel) auf ca. 230 MB.
    static let zoomedPixelSize = 6144

    /// Merkt sich Schlüssel (`url|localPath`), deren Quelle nach dem Dekodieren
    /// keinen HDR-Headroom (`contentHeadroom <= 1`) hat, damit beim Reinzoomen oder
    /// erneuten Öffnen nicht nochmals dekodiert wird.
    private static let sdrCache = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    static let supportedExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "avif", "jxl", "png"
    ]

    /// Prüft anhand von Dateiname und Originalpfad, ob das Asset HDR tragen kann.
    /// Ab Immich v4.0.0 erzeugt der Server auch für Camera RAWs HDR-Previews (JPEG/JXL).
    static func mayContainHDR(fileName: String, path: String? = nil) -> Bool {
        if MediaType.isRawFile(fileName: fileName, path: path) {
            return true
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            return supportedExtensions.contains(ext)
        }
        if let path {
            let pathExt = (path as NSString).pathExtension.lowercased()
            return supportedExtensions.contains(pathExt)
        }
        return false
    }

    /// Gibt an, ob beim Fehlen von HDR in der Server-Preview noch das Original geladen werden soll.
    /// Für RAWs `false` (ihr HDR steckt nur in der v4-Preview, nicht in einer rohen 50-MB-Sensor-Datei).
    /// Für reguläre Formate wie iPhone-HEIC mit Gain-Map `true`, da Immich v4 diese serverseitig noch als SDR-Preview ausliefert.
    static func needsOriginalFallback(fileName: String, path: String? = nil) -> Bool {
        if MediaType.isRawFile(fileName: fileName, path: path) {
            return false
        }
        return mayContainHDR(fileName: fileName, path: path)
    }

    static func isKnownSDR(_ key: String) -> Bool {
        sdrCache.withLock { $0.contains(key) }
    }

    static func markAsSDR(_ key: String) {
        sdrCache.withLock { _ = $0.insert(key) }
    }

    static func clearSDRCache() {
        sdrCache.withLock { $0.removeAll() }
    }

    /// Prüft ohne Pixeldekodierung anhand von Aux-Daten (Gain-Map) und Farbtiefe/Profil,
    /// ob die Bildquelle überhaupt HDR-Informationen enthalten kann.
    static func hasHDRMetadata(source: CGImageSource, properties: [CFString: Any]? = nil) -> Bool {
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
            return true
        }
        if #available(macOS 15.0, iOS 18.0, *),
           CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil {
            return true
        }
        // Native HDR-JPEG-XL-Previews aus Immich v4.0.0 tragen CICP-Metadaten, füllen aber in ImageIO
        // nicht immer einen ProfileName-String — daher immer über kCGImageSourceDecodeToHDR prüfen
        // (SDR-JXLs landen anschließend direkt im sdrCache).
        if (CGImageSourceGetType(source) as String?) == "public.jpeg-xl" {
            return true
        }
        let props = properties ?? (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        if let depth = props?[kCGImagePropertyDepth] as? Int, depth > 8 {
            return true
        }
        if let profile = props?[kCGImagePropertyProfileName] as? String {
            let upper = profile.uppercased()
            if upper.contains("HDR") || upper.contains("HLG") || upper.contains("PQ")
                || upper.contains("2100") || upper.contains("2020") {
                return true
            }
        }
        return false
    }

    /// Dekodiert eine Bildquelle mit `kCGImageSourceDecodeToHDR` (wendet Gain-Maps an und erhält HLG/PQ-Lichter).
    /// Liefert `(image, decoded)`: `decoded == true` bei `image == nil` bedeutet, dass die Datei gültig ist,
    /// aber keinen HDR-Headroom (`contentHeadroom <= 1`) besitzt.
    static func decodeHDR(from source: CGImageSource, maxPixelSize: Int) -> (image: CGImage?, decoded: Bool) {
        var resolvedMax = maxPixelSize
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        if let props {
            if !hasHDRMetadata(source: source, properties: props) {
                return (nil, true)
            }
            if let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int,
               w > 0, h > 0 {
                resolvedMax = min(maxPixelSize, max(w, h))
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: resolvedMax,
            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return (nil, false)
        }
        guard cgImage.contentHeadroom > 1.0 else {
            return (nil, true)
        }
        return (cgImage, true)
    }

    static func decodeHDR(data: Data, maxPixelSize: Int) -> (image: CGImage?, decoded: Bool) {
        let srcOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, srcOptions) else {
            return (nil, false)
        }
        return decodeHDR(from: source, maxPixelSize: maxPixelSize)
    }

    static func decodeHDR(url: URL, maxPixelSize: Int) -> (image: CGImage?, decoded: Bool) {
        let srcOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOptions) else {
            return (nil, false)
        }
        return decodeHDR(from: source, maxPixelSize: maxPixelSize)
    }
}
