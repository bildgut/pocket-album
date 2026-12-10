import Foundation

/// Reine, plattformneutrale Hilfslogik für die Schnell-Bewertung über die Zifferntasten `0`–`5`.
enum RatingShortcut {

    /// Liefert den Bewertungswert (`0...5`) für eine gedrückte Taste ohne verbotene Modifier
    /// (Command, Control, Option). Alles andere ergibt `nil`.
    static func rating(for characters: String, hasForbiddenModifiers: Bool) -> Int? {
        guard !hasForbiddenModifiers else { return nil }
        switch characters {
        case "0": return 0
        case "1": return 1
        case "2": return 2
        case "3": return 3
        case "4": return 4
        case "5": return 5
        default: return nil
        }
    }

    /// Formatiert das dezente Toast-Feedback für eine Bewertung (`0...5`).
    static func toastMessage(for rating: Int) -> String {
        let clamped = min(max(rating, 0), 5)
        guard clamped > 0 else { return "Bewertung entfernt" }
        return String(repeating: "★", count: clamped) + String(repeating: "☆", count: 5 - clamped)
    }

    /// Normalisiert eine Bewertung (`1...5` → `Int`, `0` oder außerhalb → `nil`).
    static func normalizedRating(_ rating: Int) -> Int? {
        (1...5).contains(rating) ? rating : nil
    }

    /// Erstellt eine Kopie von `asset` mit aktualisiertem `exifInfo.rating` (`0` → `nil`),
    /// ohne sonstige EXIF-, Personen-, Tag- oder Stapelfelder zu verlieren.
    static func applyingRating(_ rating: Int, to asset: Asset) -> Asset {
        let targetRating = normalizedRating(rating)
        if asset.exifInfo == nil && targetRating == nil {
            return asset
        }

        let updatedExif: ExifInfo?
        if let exif = asset.exifInfo {
            updatedExif = ExifInfo(
                make: exif.make,
                model: exif.model,
                exifImageWidth: exif.exifImageWidth,
                exifImageHeight: exif.exifImageHeight,
                fileSizeInByte: exif.fileSizeInByte,
                city: exif.city,
                state: exif.state,
                country: exif.country,
                latitude: exif.latitude,
                longitude: exif.longitude,
                focalLength: exif.focalLength,
                fNumber: exif.fNumber,
                iso: exif.iso,
                exposureTime: exif.exposureTime,
                lensModel: exif.lensModel,
                description: exif.description,
                rating: targetRating,
                dateTimeOriginal: exif.dateTimeOriginal
            )
        } else {
            updatedExif = ExifInfo(
                make: nil,
                model: nil,
                exifImageWidth: nil,
                exifImageHeight: nil,
                fileSizeInByte: nil,
                city: nil,
                state: nil,
                country: nil,
                latitude: nil,
                longitude: nil,
                focalLength: nil,
                fNumber: nil,
                iso: nil,
                exposureTime: nil,
                lensModel: nil,
                description: nil,
                rating: targetRating,
                dateTimeOriginal: nil
            )
        }

        return Asset(
            id: asset.id,
            type: asset.type,
            originalFileName: asset.originalFileName,
            originalPath: asset.originalPath,
            orientation: asset.orientation,
            fileCreatedAt: asset.fileCreatedAt,
            fileModifiedAt: asset.fileModifiedAt,
            localDateTime: asset.localDateTime,
            createdAt: asset.createdAt,
            isFavorite: asset.isFavorite,
            isArchived: asset.isArchived,
            duration: asset.duration,
            thumbhash: asset.thumbhash,
            isTrashed: asset.isTrashed,
            isOffline: asset.isOffline,
            isEdited: asset.isEdited,
            exifInfo: updatedExif,
            people: asset.people,
            tags: asset.tags,
            width: asset.effectiveWidth,
            height: asset.effectiveHeight,
            stackId: asset.stackId,
            stackCount: asset.stackCount,
            stackPrimaryAssetId: asset.stackPrimaryAssetId,
            stackBadgeText: asset.stackBadgeText,
            livePhotoVideoId: asset.livePhotoVideoId,
            visibility: asset.visibility,
            checksum: asset.checksum
        )
    }
}
