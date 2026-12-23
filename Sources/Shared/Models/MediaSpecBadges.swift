import Foundation

/// Einzelnes technisches Kamera-/Format-Badge im Stil eines Objektiv-Datenblatts.
struct MediaSpecBadge: Equatable, Hashable, Sendable, Identifiable {
    enum Kind: String, Sendable {
        case raw
        case hdr
        case codec
        case live
        case videoResolution
    }

    enum Style: String, Sendable {
        case outlined
        case filled
        case accentGold
    }

    let id: String
    let label: String
    let kind: Kind
    let style: Style
}

/// Einzelner Monospace-Belichtungswert (z. B. `24` / `MM`, `ƒ/1.8` / `BLENDE`).
struct ExposureSpecItem: Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let value: String
    let unit: String
}

/// Leitet technische Format-Badges und strukturierte Belichtungsdaten
/// ohne Plattform-Abhängigkeiten aus Datei- und EXIF-Metadaten ab.
enum MediaSpecExtractor {
    private static let cameraRAWExtensions: Set<String> = [
        "CR2", "CR3", "NEF", "ARW", "RAF", "ORF", "RW2",
        "PEF", "SRW", "IIQ", "3FR", "FFF", "GPR"
    ]

    private static let videoContainerExtensions: Set<String> = [
        "MOV", "MP4", "M4V", "MKV", "WEBM", "AVI"
    ]

    static func badges(
        fileName: String,
        isVideo: Bool,
        isLivePhoto: Bool,
        isHDR: Bool,
        width: Int?,
        height: Int?,
        includeStandardFormats: Bool = false
    ) -> [MediaSpecBadge] {
        var result: [MediaSpecBadge] = []

        let ext = ((fileName as NSString).pathExtension)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        if !ext.isEmpty {
            if ext == "DNG" {
                result.append(MediaSpecBadge(id: "fmt-dng", label: "DNG", kind: .raw, style: .outlined))
            } else if cameraRAWExtensions.contains(ext) {
                result.append(MediaSpecBadge(id: "fmt-raw", label: "RAW", kind: .raw, style: .outlined))
            } else if ext == "JXL" {
                result.append(MediaSpecBadge(id: "fmt-jxl", label: "JXL", kind: .codec, style: .filled))
            } else if ext == "HEIC" || ext == "HEIF" {
                result.append(MediaSpecBadge(id: "fmt-heic", label: "HEIC", kind: .codec, style: .filled))
            } else if ext == "GIF" {
                result.append(MediaSpecBadge(id: "fmt-gif", label: "GIF", kind: .codec, style: .outlined))
            } else if ext == "WEBP" {
                result.append(MediaSpecBadge(id: "fmt-webp", label: "WEBP", kind: .codec, style: .outlined))
            } else if ext == "PNG" {
                result.append(MediaSpecBadge(id: "fmt-png", label: "PNG", kind: .codec, style: .outlined))
            } else if ext == "JPG" || ext == "JPEG" {
                if includeStandardFormats {
                    result.append(MediaSpecBadge(id: "fmt-jpg", label: "JPG", kind: .codec, style: .outlined))
                }
            } else if videoContainerExtensions.contains(ext) {
                if includeStandardFormats {
                    result.append(MediaSpecBadge(id: "fmt-\(ext.lowercased())", label: ext, kind: .codec, style: .outlined))
                }
            } else if includeStandardFormats {
                result.append(MediaSpecBadge(id: "fmt-\(ext.lowercased())", label: ext, kind: .codec, style: .outlined))
            }
        }

        if isHDR {
            result.append(MediaSpecBadge(id: "hdr", label: "HDR", kind: .hdr, style: .accentGold))
        }

        if isLivePhoto {
            result.append(MediaSpecBadge(id: "live", label: "LIVE", kind: .live, style: .outlined))
        }

        if isVideo {
            let maxDimension = max(width ?? 0, height ?? 0)
            if maxDimension >= 3840 {
                result.append(MediaSpecBadge(id: "res-4k", label: "4K", kind: .videoResolution, style: .filled))
            } else if maxDimension >= 1920 {
                result.append(MediaSpecBadge(id: "res-hd", label: "HD", kind: .videoResolution, style: .outlined))
            }
        }

        return result
    }

    static func exposureItems(
        focalLength: Double?,
        fNumber: Double?,
        exposureTime: String?,
        iso: Double?
    ) -> [ExposureSpecItem] {
        var items: [ExposureSpecItem] = []

        if let focalLength, focalLength.isFinite, focalLength > 0 {
            items.append(ExposureSpecItem(id: "focal", value: trimmedDecimal(focalLength), unit: "MM"))
        }

        if let fNumber, fNumber.isFinite, fNumber > 0 {
            items.append(ExposureSpecItem(id: "aperture", value: "ƒ/\(trimmedDecimal(fNumber))", unit: "BLENDE"))
        }

        if let shutter = formattedShutter(exposureTime) {
            items.append(ExposureSpecItem(id: "shutter", value: shutter, unit: "S"))
        }

        if let iso, iso.isFinite, iso > 0 {
            items.append(ExposureSpecItem(id: "iso", value: trimmedDecimal(iso), unit: "ISO"))
        }

        return items
    }

    /// Formatiert Immich-Belichtungszeiten (`"1/250"`, `"0.004"`, `"2"`) ohne Einheit.
    static func formattedShutter(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if trimmed.contains("/") {
            return trimmed
        }
        guard let value = Double(trimmed), value.isFinite, value > 0 else {
            return nil
        }
        if value < 1 {
            return "1/\(Int((1 / value).rounded()))"
        }
        return trimmedDecimal(value)
    }

    /// Ganze Zahlen ohne Nachkommastelle, sonst genau eine (`1.8`, `24`, `100`).
    static func trimmedDecimal(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}
