import Foundation

/// Payload für einen "bearbeitetes Bild hochladen"-Aufruf.
///
/// Genau eines von `data` / `fileURL` ist gesetzt: `data` für Editoren, die das
/// Ergebnis im Speicher halten (Straighten, Anpassungen), `fileURL` für Pfade, die
/// schon eine Datei auf der Platte haben (externer Editor).
struct EditedUpload {
    let data: Data?
    let fileURL: URL?
    let fileName: String
    let fileCreatedAt: String
    let fileModifiedAt: String
}

/// Konsolidiert die drei zuvor fast identischen "bearbeitetes Bild hochladen"-Pfade
/// (`PhotoStraightenViewModel`, `ImageAdjustmentsViewModel`, `ExternalEditorService`)
/// zu einer gemeinsamen Implementierung. Reiner Refactor — das Verhalten ist 1:1 aus
/// den drei Originalen übernommen, nur die Beschaffung der Quelldatei ist neu (siehe
/// unten).
enum EditedAssetUploadService {

    // MARK: - Öffentliche API

    /// Lädt die bearbeitete Datei als neues Asset hoch. Original bleibt unangetastet.
    /// - Returns: ID des neuen Assets.
    static func upload(
        _ u: EditedUpload,
        apiClient: ImmichAPIClient,
        onProgress: (@Sendable (_ bytesSent: Int64, _ expectedBytes: Int64) -> Void)? = nil
    ) async throws -> String {
        let (sourceURL, cleanupSource) = try sourceFileURL(for: u)
        defer { cleanupSource() }
        return try await uploadFile(sourceURL, upload: u, apiClient: apiClient, onProgress: onProgress)
    }

    /// Lädt hoch und stapelt das neue Asset auf `primaryAssetId`.
    ///
    /// Stack-Erstellung: Fehler ist nicht fatal (nur Log) — bleibt das Original
    /// bestehen, sonst lägen zwei fast gleiche Fotos lose nebeneinander in der
    /// Timeline. Ein gescheiterter Stack-Aufruf ändert daran nichts Kritisches.
    ///
    /// - Parameter mitMetadatenVomOriginal: Überträgt Alben und Favoritenstern des
    ///   Originals auf die neue Fassung. Die Editier-Wege setzen das: Wer ein Foto
    ///   aus einem Album heraus zuschneidet und „Neues Foto erstellen" wählt, erwartet
    ///   den Zuschnitt im selben Album — vorher landete er in keinem, und das Album
    ///   zeigte weiter nur die unbeschnittene Fassung. Der Vorgabewert `false` hält
    ///   das Nachreichen von Apple-Photos-Originalen unverändert: Dort ist das neue
    ///   Asset keine Bearbeitung, sondern die fehlende Quelldatei.
    @discardableResult
    static func uploadAndStack(
        _ u: EditedUpload,
        primaryAssetId: String,
        mitMetadatenVomOriginal: Bool = false,
        apiClient: ImmichAPIClient
    ) async throws -> String {
        let newId = try await upload(u, apiClient: apiClient)
        do {
            _ = try await apiClient.createStack(primaryAssetId: primaryAssetId, childAssetIds: [newId])
            AppLogger.ui.info("EditedAssetUploadService: neues Asset \(newId) auf Original \(primaryAssetId) gestapelt")
        } catch {
            AppLogger.ui.warning("EditedAssetUploadService: Stapeln fehlgeschlagen: \(error)")
        }
        if mitMetadatenVomOriginal {
            await uebertrageMetadaten(von: primaryAssetId, auf: newId, apiClient: apiClient)
        }
        return newId
    }

    /// Überträgt Alben und Favoritenstern von einem Asset auf ein anderes.
    ///
    /// **Bewusst nach dem Upload und bewusst ohne `throw`** — anders als in
    /// ``uploadAndReplace(_:originalAsset:apiClient:)``. Dort muss das Lesen der
    /// Metadaten *vor* dem Upload gelingen und darf abbrechen, weil das Original
    /// danach in den Papierkorb wandert: Ein Fehlschlag kostete sonst die
    /// Albumzugehörigkeit des Fotos. Beim Stapeln bleibt das Original samt seinen
    /// Alben unangetastet, also wäre ein Abbruch der teurere Fehler — er würfe eine
    /// fertig hochgeladene Bearbeitung weg, um eine Zugehörigkeit zu retten, die noch
    /// da ist. Deshalb hier: melden, nicht scheitern.
    static func uebertrageMetadaten(
        von originalId: String,
        auf neueId: String,
        apiClient: ImmichAPIClient
    ) async {
        do {
            let istFavorit = try await apiClient.getAssetDetail(id: originalId).isFavorite
            let albumIds = try await apiClient.getAlbumsForAsset(assetId: originalId).map(\.id)
            AppLogger.ui.info("EditedAssetUploadService: übernehme vom Original \(originalId) – Favorit=\(istFavorit), Alben=\(albumIds.count)")

            if istFavorit {
                try await apiClient.toggleFavorite(assetId: neueId, isFavorite: true)
            }
            // Einzeln, damit ein Album, das den Zusatz ablehnt (etwa ein geteiltes ohne
            // Schreibrecht), die übrigen nicht mitnimmt.
            for albumId in albumIds {
                do {
                    try await apiClient.addAssetsToAlbum(albumId: albumId, assetIds: [neueId])
                    AppLogger.ui.info("EditedAssetUploadService: \(neueId) zu Album \(albumId) hinzugefügt")
                } catch {
                    AppLogger.ui.warning("EditedAssetUploadService: \(neueId) nicht zu Album \(albumId) hinzugefügt: \(error.localizedDescription)")
                }
            }
        } catch {
            AppLogger.ui.warning("EditedAssetUploadService: Metadaten des Originals \(originalId) nicht übernommen: \(error.localizedDescription)")
        }
    }

    /// Momentaufnahme aller Server-Metadaten, die vor dem Ersetzen vom Original
    /// gesichert und vor dem Löschen auf das neue Asset übertragen werden.
    struct OriginalMetadataSnapshot: Equatable, Sendable {
        let isFavorite: Bool
        let isArchived: Bool
        let description: String?
        let rating: Int?
        let dateTimeOriginal: String?
        let latitude: Double?
        let longitude: Double?
        let albumIds: [String]
        let tagIds: [String]

        init(detail: Asset, albumIds: [String], fallbackToFileCreatedAt: Bool = false) {
            self.isFavorite = detail.isFavorite
            self.isArchived = detail.isArchived
            let trimmedDesc = detail.exifInfo?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.description = (trimmedDesc?.isEmpty == false) ? detail.exifInfo?.description : nil
            self.rating = detail.exifInfo?.rating
            if let dto = detail.exifInfo?.dateTimeOriginal, !dto.isEmpty {
                self.dateTimeOriginal = dto
            } else if fallbackToFileCreatedAt, !detail.fileCreatedAt.isEmpty {
                self.dateTimeOriginal = detail.fileCreatedAt
            } else {
                self.dateTimeOriginal = nil
            }
            if let lat = detail.exifInfo?.latitude, let lon = detail.exifInfo?.longitude {
                self.latitude = lat
                self.longitude = lon
            } else {
                self.latitude = nil
                self.longitude = nil
            }
            self.albumIds = albumIds
            self.tagIds = detail.tags?.map(\.id) ?? []
        }

        var hasMetadataFieldsToUpdate: Bool {
            description != nil || rating != nil || dateTimeOriginal != nil
        }
    }

    /// Ergebnis des Ersetzen-Pfads.
    ///
    /// Neben der neuen Asset-ID liefert dies den vom Original übernommenen
    /// Favoritenstatus zurück — Aufrufer bauen daraus im Fehlerfall (Re-Fetch des
    /// neuen Assets scheitert) ein optimistisches Fallback-Asset fürs Grid, so wie es
    /// die drei Originalimplementierungen taten.
    struct ReplaceResult {
        let newAssetId: String
        let isFavorite: Bool
    }

    /// Baut den Zieldateinamen beim Ersetzen durch eine lokale Datei:
    /// behält den ursprünglichen Stammnamen des Originals und übernimmt die Endung
    /// der neuen Datei (z. B. `IMG_1234.MOV` + `crunched.mp4` → `IMG_1234.mp4`).
    static func replacementFileName(originalFileName: String, replacementURL: URL) -> String {
        let newExt = replacementURL.pathExtension
        guard !newExt.isEmpty else { return originalFileName }
        let stem = (originalFileName as NSString).deletingPathExtension
        guard !stem.isEmpty else { return replacementURL.lastPathComponent }
        return "\(stem).\(newExt)"
    }

    /// Ersetzt ein bestehendes Asset durch eine lokale Datei (z. B. ein mit Video-Crunch
    /// verkleinertes Video), überträgt alle Server-Metadaten (Aufnahmedatum, GPS,
    /// Beschreibung, Bewertung, Favorit, Archiv, Alben, Tags) und verschiebt erst danach
    /// das Original in den Papierkorb.
    static func replaceAssetWithLocalFile(
        fileURL: URL,
        originalAsset: Asset,
        apiClient: ImmichAPIClient,
        onProgress: (@Sendable (_ bytesSent: Int64, _ expectedBytes: Int64) -> Void)? = nil,
        onPhaseChange: (@Sendable (String) -> Void)? = nil
    ) async throws -> ReplaceResult {
        let upload = EditedUpload(
            data: nil,
            fileURL: fileURL,
            fileName: replacementFileName(
                originalFileName: originalAsset.originalFileName,
                replacementURL: fileURL
            ),
            fileCreatedAt: originalAsset.fileCreatedAt,
            fileModifiedAt: originalAsset.fileModifiedAt
        )
        return try await uploadAndReplace(
            upload,
            originalAsset: originalAsset,
            preserveOriginalTimestamp: true,
            apiClient: apiClient,
            onProgress: onProgress,
            onPhaseChange: onPhaseChange
        )
    }

    /// Lädt hoch, überträgt alle Server-Metadaten (Favorit, Archiv, Datum, GPS,
    /// Beschreibung, Bewertung, Alben, Tags) des Originals auf das neue Asset und
    /// verschiebt danach das Original in den Papierkorb.
    static func uploadAndReplace(
        _ u: EditedUpload,
        originalAsset: Asset,
        preserveOriginalTimestamp: Bool = false,
        apiClient: ImmichAPIClient,
        onProgress: (@Sendable (_ bytesSent: Int64, _ expectedBytes: Int64) -> Void)? = nil,
        onPhaseChange: (@Sendable (String) -> Void)? = nil
    ) async throws -> ReplaceResult {
        // Alle Metadaten stehen **vor** dem Hochladen — hier ist noch nichts
        // geschehen, ein Abbruch lässt die Bibliothek unberührt.
        //
        // Zuvor stand hier zweimal `try?`: Schlug eine Abfrage fehl, blieben
        // `isFavorite` false und `albumIds` leer, das Original wanderte trotzdem in
        // den Papierkorb — und die bearbeitete Fassung stand danach in keinem Album.
        onPhaseChange?("Metadaten werden gelesen…")
        let snapshot: OriginalMetadataSnapshot
        do {
            let detail = try await apiClient.getAssetDetail(id: originalAsset.id)
            let albumIds = try await apiClient.getAlbumsForAsset(assetId: originalAsset.id).map(\.id)
            snapshot = OriginalMetadataSnapshot(
                detail: detail,
                albumIds: albumIds,
                fallbackToFileCreatedAt: preserveOriginalTimestamp
            )
        } catch {
            throw ImageEditingError.originalMetadataUnavailable(
                underlying: error.localizedDescription
            )
        }
        AppLogger.ui.info(
            "EditedAssetUploadService: original metadata – isFavorite=\(snapshot.isFavorite), isArchived=\(snapshot.isArchived), albums=\(snapshot.albumIds.count), tags=\(snapshot.tagIds.count), hasGPS=\(snapshot.latitude != nil)"
        )

        // --- Upload der neuen Datei ---
        onPhaseChange?("Wird hochgeladen…")
        let newId = try await upload(u, apiClient: apiClient, onProgress: onProgress)
        AppLogger.ui.info("EditedAssetUploadService: uploaded new asset \(newId), deleteOriginal=true")

        // --- Erst vollständig übertragen, dann Original in den Papierkorb ---
        // Ein Fehlschlag bricht hier ab, bevor gelöscht wird: Dann liegen zwar zwei
        // Fassungen in der Bibliothek, aber keine verliert Metadaten oder Alben.
        onPhaseChange?("Metadaten werden übertragen…")
        if snapshot.isFavorite {
            try await apiClient.toggleFavorite(assetId: newId, isFavorite: true)
            AppLogger.ui.info("EditedAssetUploadService: set favorite on new asset \(newId)")
        }
        if snapshot.isArchived {
            try await apiClient.toggleArchive(assetId: newId, isArchived: true)
            AppLogger.ui.info("EditedAssetUploadService: set archived on new asset \(newId)")
        }
        if snapshot.hasMetadataFieldsToUpdate {
            try await apiClient.updateAssetMetadata(
                assetId: newId,
                description: snapshot.description,
                dateTimeOriginal: snapshot.dateTimeOriginal,
                rating: snapshot.rating
            )
            AppLogger.ui.info("EditedAssetUploadService: copied metadata (date/description/rating) to \(newId)")
        }
        if let lat = snapshot.latitude, let lon = snapshot.longitude {
            try await apiClient.updateAssetLocation(assetId: newId, latitude: lat, longitude: lon)
            AppLogger.ui.info("EditedAssetUploadService: copied GPS location to \(newId)")
        }
        for albumId in snapshot.albumIds {
            try await apiClient.addAssetsToAlbum(albumId: albumId, assetIds: [newId])
            AppLogger.ui.info("EditedAssetUploadService: added new asset \(newId) to album \(albumId)")
        }
        for tagId in snapshot.tagIds {
            try await apiClient.tagAssets(tagId: tagId, assetIds: [newId])
            AppLogger.ui.info("EditedAssetUploadService: copied tag \(tagId) to \(newId)")
        }

        // Upload + Metadaten immer vor Delete. `force: false` → Papierkorb, keine endgültige Löschung.
        try await apiClient.deleteAssets(ids: [originalAsset.id], force: false)
        AppLogger.ui.info("EditedAssetUploadService: moved original \(originalAsset.id) to trash")

        return ReplaceResult(newAssetId: newId, isFavorite: snapshot.isFavorite)
    }

    // MARK: - Netzwerk-Upload

    private static func uploadFile(
        _ sourceURL: URL,
        upload u: EditedUpload,
        apiClient: ImmichAPIClient,
        onProgress: (@Sendable (_ bytesSent: Int64, _ expectedBytes: Int64) -> Void)? = nil
    ) async throws -> String {
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if u.fileURL != nil && fileSize >= ResumableUploadClient.defaultThresholdBytes {
            let resumableClient = ResumableUploadClient(apiClient: apiClient)
            do {
                let response = try await resumableClient.uploadFile(
                    fileURL: sourceURL,
                    fileName: u.fileName,
                    fileCreatedAt: u.fileCreatedAt,
                    fileModifiedAt: u.fileModifiedAt,
                    onProgress: onProgress
                )
                return response.id
            } catch ResumableUploadError.unsupportedByServer {
                // Fallback auf POST /api/assets
            }
        }

        let url = apiClient.baseURL.appending(path: "api/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        apiClient.applyAuthHeaders(to: &request)

        let boundary = UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // MIME-Typ aus der (schon korrekt gewählten) Endung des Zieldateinamens —
        // nicht aus der tatsächlichen Quelldatei, deren Temp-Name im `data:`-Fall
        // keine Endung trägt.
        let mimeType = MIMEType.mimeType(for: URL(fileURLWithPath: u.fileName))

        let bodyURL = try writeMultipartBody(
            fileURL: sourceURL,
            fileName: u.fileName,
            mimeType: mimeType,
            boundary: boundary,
            fields: [
                "fileCreatedAt": u.fileCreatedAt,
                "fileModifiedAt": u.fileModifiedAt,
            ]
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        let delegate: any URLSessionTaskDelegate = onProgress.map {
            UploadProgressDelegate(onProgress: $0)
        } ?? SichereWeiterleitung.shared

        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: bodyURL, delegate: delegate)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try JSONDecoder().decode(UploadResponse.self, from: data).id
    }

    /// Liefert die Quelldatei für den Upload plus eine Aufräum-Funktion.
    ///
    /// Bei `data` wird der Inhalt erst in eine Temp-Datei geschrieben — der Multipart-
    /// Rumpf wird immer auf die Platte gestreamt (siehe `writeMultipartBody`), auch für
    /// den `data:`-Fall. Grund: kommende 60-MP-HEIC-Exporte sollen nicht doppelt im
    /// Speicher liegen (Data → Multipart-Data → httpBody).
    private static func sourceFileURL(for u: EditedUpload) throws -> (url: URL, cleanup: () -> Void) {
        switch (u.data, u.fileURL) {
        case (let data?, nil):
            let tempURL = FileManager.default.temporaryDirectory
                .appending(path: "edited-upload-source-\(UUID().uuidString)")
            try data.write(to: tempURL)
            return (tempURL, { try? FileManager.default.removeItem(at: tempURL) })
        case (nil, let fileURL?):
            return (fileURL, {})
        default:
            preconditionFailure("EditedUpload: genau eines von data/fileURL muss gesetzt sein")
        }
    }

    // MARK: - Multipart Body (auf Disk gestreamt)

    /// Schreibt den Multipart-Rumpf in eine temporäre Datei und liefert deren Pfad.
    ///
    /// Die Nutzdatei wird dabei in 256-KB-Häppchen umkopiert statt am Stück gelesen —
    /// dasselbe Vorgehen wie in `UploadManager.performUpload`, wo der Quelltext es mit
    /// „avoids loading entire video into memory" begründet. Übernommen aus
    /// `ExternalEditorService.writeMultipartBody`.
    ///
    /// `internal` statt `private`, damit der Aufbau des Rumpfes im Test prüfbar ist:
    /// Der Sendevorgang selbst läuft über `URLSession.shared` und ist im Test nicht
    /// erreichbar.
    static func writeMultipartBody(
        fileURL: URL,
        fileName: String,
        mimeType: String,
        boundary: String,
        fields: [String: String]
    ) throws -> URL {
        let bodyURL = FileManager.default.temporaryDirectory
            .appending(path: "edit-upload-\(UUID().uuidString).multipart")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil)

        let handle = try FileHandle(forWritingTo: bodyURL)
        defer { try? handle.close() }

        func schreibe(_ text: String) throws {
            try handle.write(contentsOf: Data(text.utf8))
        }

        // Feste Reihenfolge: Ein Dictionary hat keine, und ein Rumpf, der sich von Lauf
        // zu Lauf umsortiert, ließe sich weder vergleichen noch prüfen.
        for name in fields.keys.sorted() {
            try schreibe("--\(boundary)\r\n")
            try schreibe("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try schreibe("\(fields[name] ?? "")\r\n")
        }

        try schreibe("--\(boundary)\r\n")
        try schreibe("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(fileName)\"\r\n")
        try schreibe("Content-Type: \(mimeType)\r\n\r\n")

        let quelle = try FileHandle(forReadingFrom: fileURL)
        defer { try? quelle.close() }
        while let block = try quelle.read(upToCount: 256 * 1024), !block.isEmpty {
            try handle.write(contentsOf: block)
        }

        try schreibe("\r\n--\(boundary)--\r\n")
        return bodyURL
    }
}

/// Gedrosselter `URLSessionTaskDelegate` für Live-Upload-Fortschritt beim Ersetzen
/// großer Dateien — delegiert Redirect-Prüfungen unverändert an `SichereWeiterleitung`.
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var lastEmitTime: CFAbsoluteTime = 0

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let isDone = totalBytesExpectedToSend > 0 && totalBytesSent >= totalBytesExpectedToSend
        lock.lock()
        let shouldEmit: Bool
        if isDone || (now - lastEmitTime) >= 0.1 {
            lastEmitTime = now
            shouldEmit = true
        } else {
            shouldEmit = false
        }
        lock.unlock()
        if shouldEmit {
            onProgress(totalBytesSent, totalBytesExpectedToSend)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        SichereWeiterleitung.shared.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }
}
