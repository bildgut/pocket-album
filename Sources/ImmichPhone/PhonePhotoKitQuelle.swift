import Foundation
import Photos

/// Exportierte Originaldatei(en) eines Apple-Fotos inkl. Aufräum-Closure für temporäre Ordner.
struct PhoneExportierteDatei: Sendable {
    let dateiURL: URL
    let dateiname: String
    let erstellungsDatum: Date
    let aenderungsDatum: Date
    let istFavorit: Bool
    let livePhotoVideoURL: URL?
    let livePhotoVideoName: String?
    let cleanup: @Sendable () -> Void
}

/// Abstraktion über `PHPhotoLibrary` / `PHAssetResourceManager`, damit Scans und Uploads
/// vollständig ohne System-Berechtigungsdialoge getestet werden können.
protocol PhonePhotoAssetQuelle: Sendable {
    func ladeAlben() async -> [PhoneAppleAlbumInfo]
    func ladeKandidaten(quelle: PhoneImportQuelle) async -> [PhoneImportKandidat]
    func berechneLokalenSHA1(fuer localIdentifier: String) async -> ApplePhotoHashErgebnis
    func exportiereOriginal(fuer localIdentifier: String) async throws -> PhoneExportierteDatei
}

/// Produktive PhotoKit-Anbindung (strikt nur lesend, ohne private APIs).
struct PhonePhotoKitQuelle: PhonePhotoAssetQuelle {

    func ladeAlben() async -> [PhoneAppleAlbumInfo] {
        await Task.detached(priority: .userInitiated) {
            var ergebnis: [PhoneAppleAlbumInfo] = []
            let sammelArten: [(PHAssetCollectionType, PHAssetCollectionSubtype)] = [
                (.smartAlbum, .smartAlbumFavorites),
                (.smartAlbum, .smartAlbumVideos),
                (.album, .any)
            ]

            for (typ, subtyp) in sammelArten {
                let sammlungen = PHAssetCollection.fetchAssetCollections(with: typ, subtype: subtyp, options: nil)
                sammlungen.enumerateObjects { sammlung, _, _ in
                    let titel = sammlung.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !titel.isEmpty else { return }
                    let optionen = PHFetchOptions()
                    optionen.predicate = NSPredicate(
                        format: "mediaType == %d || mediaType == %d",
                        PHAssetMediaType.image.rawValue,
                        PHAssetMediaType.video.rawValue
                    )
                    let anzahl = PHAsset.fetchAssets(in: sammlung, options: optionen).count
                    guard anzahl > 0 else { return }
                    ergebnis.append(PhoneAppleAlbumInfo(id: sammlung.localIdentifier, titel: titel, anzahl: anzahl))
                }
            }
            return ergebnis
        }.value
    }

    func ladeKandidaten(quelle: PhoneImportQuelle) async -> [PhoneImportKandidat] {
        await Task.detached(priority: .userInitiated) {
            let optionen = PHFetchOptions()
            optionen.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

            let result: PHFetchResult<PHAsset>
            switch quelle {
            case .zeitraum(let zeitraum):
                if let start = zeitraum.startDatum() {
                    optionen.predicate = NSPredicate(
                        format: "(mediaType == %d || mediaType == %d) AND creationDate >= %@",
                        PHAssetMediaType.image.rawValue,
                        PHAssetMediaType.video.rawValue,
                        start as NSDate
                    )
                } else {
                    optionen.predicate = NSPredicate(
                        format: "mediaType == %d || mediaType == %d",
                        PHAssetMediaType.image.rawValue,
                        PHAssetMediaType.video.rawValue
                    )
                }
                result = PHAsset.fetchAssets(with: optionen)

            case .appleAlbum(let albumInfo):
                optionen.predicate = NSPredicate(
                    format: "mediaType == %d || mediaType == %d",
                    PHAssetMediaType.image.rawValue,
                    PHAssetMediaType.video.rawValue
                )
                let sammlungen = PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: [albumInfo.id],
                    options: nil
                )
                guard let sammlung = sammlungen.firstObject else { return [] }
                result = PHAsset.fetchAssets(in: sammlung, options: optionen)
            }

            var liste: [PhoneImportKandidat] = []
            liste.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                liste.append(Self.kandidat(aus: asset))
            }
            return liste
        }.value
    }

    /// Löst einzelne `PHAsset`-Kennungen (z. B. aus `PhotosPickerItem.itemIdentifier`) auf.
    static func ladeEinzelKandidaten(identifiers: [String]) async -> [String: PhoneImportKandidat] {
        guard !identifiers.isEmpty else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            var map: [String: PhoneImportKandidat] = [:]
            fetched.enumerateObjects { asset, _, _ in
                map[asset.localIdentifier] = kandidat(aus: asset)
            }
            return map
        }.value
    }

    func berechneLokalenSHA1(fuer localIdentifier: String) async -> ApplePhotoHashErgebnis {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else {
            return .icloudFehler
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = AppleResourcePicker.preferred(resources, mediaType: asset.mediaType) else {
            return .icloudFehler
        }
        let hasher = ApplePhotoResourceHasher()
        return await hasher.sha1Hex(for: primary, netzwerkErlaubt: false)
    }

    func exportiereOriginal(fuer localIdentifier: String) async throws -> PhoneExportierteDatei {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else {
            throw APIError.operationFailed("Photo is no longer available in Apple Photos.")
        }

        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = AppleResourcePicker.preferred(resources, mediaType: asset.mediaType) else {
            throw APIError.operationFailed("No exportable resource found for photo.")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "pocket-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let cleanup: @Sendable () -> Void = {
            try? FileManager.default.removeItem(at: tempDir)
        }

        do {
            let primaryName = sanitizedFilename(primary.originalFilename, fallback: "photo-\(UUID().uuidString)")
            let primaryURL = tempDir.appending(path: primaryName)
            try await writeResource(primary, to: primaryURL)

            var liveVideoURL: URL?
            var liveVideoName: String?
            if asset.mediaType == .image,
               asset.mediaSubtypes.contains(.photoLive),
               let pairedVideo = AppleResourcePicker.pairedVideo(resources) {
                let videoName = sanitizedFilename(pairedVideo.originalFilename, fallback: "live-\(UUID().uuidString).mov")
                let videoURL = tempDir.appending(path: videoName)
                try await writeResource(pairedVideo, to: videoURL)
                liveVideoURL = videoURL
                liveVideoName = videoName
            }

            let created = asset.creationDate ?? Date()
            let modified = asset.modificationDate ?? created
            return PhoneExportierteDatei(
                dateiURL: primaryURL,
                dateiname: primaryName,
                erstellungsDatum: created,
                aenderungsDatum: modified,
                istFavorit: asset.isFavorite,
                livePhotoVideoURL: liveVideoURL,
                livePhotoVideoName: liveVideoName,
                cleanup: cleanup
            )
        } catch {
            cleanup()
            throw error
        }
    }

    private func writeResource(_ resource: PHAssetResource, to destinationURL: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destinationURL, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private static func kandidat(aus asset: PHAsset) -> PhoneImportKandidat {
        let resources = PHAssetResource.assetResources(for: asset)
        let primary = AppleResourcePicker.preferred(resources, mediaType: asset.mediaType)
        let fallbackName = asset.mediaType == .video ? "video.mov" : "photo.jpg"
        let dateiname = primary?.originalFilename.isEmpty == false ? primary!.originalFilename : fallbackName
        let created = asset.creationDate ?? Date()
        let modified = asset.modificationDate ?? created

        return PhoneImportKandidat(
            id: asset.localIdentifier,
            dateiname: dateiname,
            erstellungsDatum: created,
            aenderungsDatum: modified,
            istVideo: asset.mediaType == .video,
            dauerSekunden: asset.duration,
            istLivePhoto: asset.mediaType == .image && asset.mediaSubtypes.contains(.photoLive),
            istFavorit: asset.isFavorite,
            status: .wirdGeprueft,
            sha1Hex: nil
        )
    }

    private func sanitizedFilename(_ raw: String, fallback: String) -> String {
        let name = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallback : name
    }
}
