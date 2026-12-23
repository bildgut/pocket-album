import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneAssetInfo Spec-Design")
struct PhoneAssetInfoSpecTests {

    @Test("Info-Blatt baut Format-Badges und strukturierte Belichtungs-Segmente")
    func badgesAndExposureParts() {
        let asset = Asset(
            id: "a1",
            type: .image,
            originalFileName: "DSC01234.ARW",
            fileCreatedAt: "2026-08-10T15:30:00.000Z",
            fileModifiedAt: "2026-08-10T15:30:00.000Z",
            isFavorite: false,
            isArchived: false,
            isTrashed: false,
            exifInfo: ExifInfo(
                make: "SONY",
                model: "ILCE-7M4",
                exifImageWidth: 7008,
                exifImageHeight: 4672,
                fileSizeInByte: 35_000_000,
                city: nil,
                state: nil,
                country: nil,
                latitude: nil,
                longitude: nil,
                focalLength: 35,
                fNumber: 2.0,
                iso: 200,
                exposureTime: "1/500",
                lensModel: nil
            ),
            livePhotoVideoId: "lv-1"
        )

        let info = PhoneAssetInfo(asset: asset, sprache: Locale(identifier: "de_DE"))
        #expect(info.formatBadges.map(\.label) == ["RAW", "LIVE"])
        #expect(info.belichtungsTeile.map(\.value) == ["35", "ƒ/2", "1/500", "200"])
        #expect(info.belichtungsTeile.map(\.unit) == ["MM", "BLENDE", "S", "ISO"])
        #expect(info.hatWie)
    }

    @Test("Normales JPG bleibt im Info-Blatt sichtbar")
    func standardJpgIncludedInSheet() {
        let asset = Asset(
            id: "a2",
            type: .image,
            originalFileName: "IMG_1000.JPEG",
            fileCreatedAt: "2026-08-10T15:30:00.000Z",
            fileModifiedAt: "2026-08-10T15:30:00.000Z",
            isFavorite: false,
            isArchived: false,
            isTrashed: false
        )
        let info = PhoneAssetInfo(asset: asset, sprache: Locale(identifier: "de_DE"))
        #expect(info.formatBadges.map(\.label) == ["JPG"])
    }
}
