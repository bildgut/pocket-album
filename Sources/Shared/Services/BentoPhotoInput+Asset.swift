import Foundation

extension BentoPhotoInput {
    init(asset: Asset) {
        self.init(
            id: asset.id,
            aspectRatio: Self.normalizedAspectRatio(
                width: asset.effectiveWidth,
                height: asset.effectiveHeight,
                orientation: asset.orientation
            ),
            city: asset.exifInfo?.city,
            state: asset.exifInfo?.state,
            country: asset.exifInfo?.country,
            localDateTime: asset.localDateTime,
            fileCreatedAt: asset.fileCreatedAt,
            cameraMake: asset.exifInfo?.make,
            cameraModel: asset.exifInfo?.model,
            lensModel: asset.exifInfo?.lensModel,
            focalLength: asset.exifInfo?.focalLength,
            fNumber: asset.exifInfo?.fNumber,
            exposureTime: asset.exifInfo?.exposureTime,
            iso: asset.exifInfo?.iso,
            latitude: asset.exifInfo?.latitude,
            longitude: asset.exifInfo?.longitude
        )
    }
}
