import Foundation
import ImageIO
import AVFoundation

// MARK: - EXIF Extraction Helper

/// Extracts the original capture date from media files (EXIF for images, Metadata for videos).
final class EXIFExtractor {

    /// Extracts the true creation date from a file URL.
    static func extractCreationDate(from url: URL) async -> Date? {
        let ext = url.pathExtension.lowercased()
        let videoExtensions: Set<String> = ["mp4", "mov", "avi", "mkv", "webm", "m4v", "mxf"]

        if videoExtensions.contains(ext) {
            return await extractVideoCreationDate(from: url)
        } else {
            return extractImageCreationDate(from: url)
        }
    }

    // MARK: - Image Extraction

    private static func extractImageCreationDate(from url: URL) -> Date? {
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else {
            return nil
        }

        // 1. Try standard EXIF DateTimeOriginal
        if let exifDict = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let dateString = exifDict[kCGImagePropertyExifDateTimeOriginal] as? String {
            if let date = parseExifDate(dateString) { return date }
        }

        // 2. Try EXIF DateTimeDigitized
        if let exifDict = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let dateString = exifDict[kCGImagePropertyExifDateTimeDigitized] as? String {
            if let date = parseExifDate(dateString) { return date }
        }

        // 3. Try TIFF DateTime
        if let tiffDict = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let dateString = tiffDict[kCGImagePropertyTIFFDateTime] as? String {
            if let date = parseExifDate(dateString) { return date }
        }

        return nil
    }

    private static func parseExifDate(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // EXIF dates format: "yyyy:MM:dd HH:mm:ss"
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"

        if let date = formatter.date(from: string) { return date }

        // Try fallback ISO-ish format just in case
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: string)
    }

    // MARK: - Video Extraction

    private static func extractVideoCreationDate(from url: URL) async -> Date? {
        let asset = AVURLAsset(url: url)
        if let creationDate = try? await asset.load(.creationDate),
           let date = try? await creationDate.load(.dateValue) {
            return date
        }

        // Fallback: Check metadata directly
        guard let metadata = try? await asset.load(.metadata) else { return nil }
        for item in metadata {
            if let key = item.commonKey, key == .commonKeyCreationDate {
                if let stringValue = try? await item.load(.stringValue),
                   let date = ISO8601DateFormatter().date(from: stringValue) {
                    return date
                }
                if let dateValue = try? await item.load(.dateValue) {
                    return dateValue
                }
            }
        }
        return nil
    }
}
