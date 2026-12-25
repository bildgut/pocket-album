import Foundation

/// Temporäre Datei aus dem systemeigenen `PhotosPicker` (Stufe 1 ohne Mediathek-Zugriff).
struct PhonePickerDateiQuelle: Sendable {
    let id: String
    let dateiURL: URL
    let dateiname: String
    let erstellungsDatum: Date
    let aenderungsDatum: Date
    let cleanup: @Sendable () -> Void
}

/// Orchestriert Vorab-Duplikatprüfung (SHA-1 gegen `/api/assets/bulk-upload-check`)
/// sowie den sequentiellen Upload von PhotoKit-Kandidaten (inkl. Live Photos)
/// und `PhotosPicker`-Dateien.
struct PhoneAppleImportDienst: Sendable {
    let quelle: any PhonePhotoAssetQuelle
    let apiClient: ImmichAPIClient
    let batchGroesse: Int

    init(
        quelle: any PhonePhotoAssetQuelle = PhonePhotoKitQuelle(),
        apiClient: ImmichAPIClient,
        batchGroesse: Int = 50
    ) {
        self.quelle = quelle
        self.apiClient = apiClient
        self.batchGroesse = max(1, batchGroesse)
    }

    // MARK: - Vorab-Scan (Stufe 2)

    func pruefeKandidaten(
        _ kandidaten: [PhoneImportKandidat],
        fortschritt: (@Sendable (_ geprueft: Int, _ gesamt: Int) -> Void)? = nil
    ) async -> [PhoneImportKandidat] {
        var ergebnis = kandidaten
        let gesamt = kandidaten.count
        var zuPruefen: [(index: Int, item: AssetBulkUploadCheckItem)] = []

        for idx in ergebnis.indices {
            if Task.isCancelled { return ergebnis }

            let hashErgebnis = await quelle.berechneLokalenSHA1(fuer: ergebnis[idx].id)
            switch hashErgebnis {
            case .hash(let hex):
                ergebnis[idx].sha1Hex = hex
                zuPruefen.append((idx, AssetBulkUploadCheckItem(id: ergebnis[idx].id, checksum: hex)))
            case .icloudFehler, .unvollständig:
                ergebnis[idx].status = .nurInICloud
            case .abgebrochen:
                ergebnis[idx].status = .wirdGeprueft
            }
            fortschritt?(idx + 1, gesamt)
        }

        guard !zuPruefen.isEmpty, !Task.isCancelled else {
            return ergebnis
        }

        let nachId = Dictionary(uniqueKeysWithValues: zuPruefen.map { ($0.item.id, $0.index) })
        var start = 0
        while start < zuPruefen.count {
            if Task.isCancelled { break }
            let end = min(start + batchGroesse, zuPruefen.count)
            let chunk = zuPruefen[start..<end].map(\.item)
            start = end

            do {
                let results = try await apiClient.checkBulkUpload(assets: chunk)
                let resultsById = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for item in chunk {
                    guard let idx = nachId[item.id] else { continue }
                    if let res = resultsById[item.id],
                       res.action == "reject",
                       let assetId = res.assetId,
                       res.isTrashed != true {
                        ergebnis[idx].status = .bereitsAufServer(assetId: assetId)
                    } else {
                        ergebnis[idx].status = .neu
                    }
                }
            } catch where error is CancellationError || Task.isCancelled {
                break
            } catch {
                for item in chunk {
                    if let idx = nachId[item.id] {
                        ergebnis[idx].status = .fehler(error.localizedDescription)
                    }
                }
            }
        }

        return ergebnis
    }

    // MARK: - Upload aus PhotoKit (Stufe 2 + Hybrid-Upgrade aus Stufe 1)

    func ladeKandidatenHoch(
        _ kandidaten: [PhoneImportKandidat],
        targetAlbumId: String?,
        fortschritt: PhoneImportFortschritt? = nil
    ) async -> PhoneImportZusammenfassung {
        var hochgeladen = 0
        var duplikate = 0
        var insAlbumHinzugefuegt = 0
        var fehlgeschlagen = 0
        var abgebrochen = false
        var fehlerMeldungen: [String] = []

        for (index, kandidat) in kandidaten.enumerated() {
            if Task.isCancelled {
                abgebrochen = true
                break
            }

            if let fortschritt {
                let h = hochgeladen, d = duplikate, f = fehlgeschlagen
                let dateiname = kandidat.dateiname
                await MainActor.run {
                    fortschritt.aktualisiere(
                        erledigt: index,
                        hochgeladen: h,
                        duplikate: d,
                        fehlgeschlagen: f,
                        aktuellerName: dateiname
                    )
                }
            }

            do {
                let export = try await quelle.exportiereOriginal(fuer: kandidat.id)
                defer { export.cleanup() }

                if Task.isCancelled {
                    abgebrochen = true
                    break
                }

                let sha1Hex = kandidat.sha1Hex ?? FileSHA1Hasher.sha1Hex(url: export.dateiURL)

                // Für iCloud-Kandidaten oder ungeprüfte Einzelbilder aus dem Picker vor Upload prüfen.
                if case .neu = kandidat.status {
                    // Bereits per Batch-Check bestätigt.
                } else if let sha1Hex,
                          let existingAssetId = try await pruefeEinzelDuplikat(id: kandidat.id, sha1Hex: sha1Hex) {
                    duplikate += 1
                    if let targetAlbumId {
                        do {
                            try await apiClient.addAssetsToAlbum(albumId: targetAlbumId, assetIds: [existingAssetId])
                            insAlbumHinzugefuegt += 1
                        } catch {
                            fehlerMeldungen.append("\(export.dateiname): \(error.localizedDescription)")
                        }
                    }
                    continue
                }

                var liveVideoId: String?
                if let liveVideoURL = export.livePhotoVideoURL {
                    let liveName = export.livePhotoVideoName ?? "\(kandidat.dateiname).mov"
                    let videoSha1 = FileSHA1Hasher.sha1Hex(url: liveVideoURL)
                    if let videoSha1,
                       let existingVideoId = try await pruefeEinzelDuplikat(id: "live-\(kandidat.id)", sha1Hex: videoSha1) {
                        liveVideoId = existingVideoId
                    } else {
                        let videoUpload = try await apiClient.uploadAsset(
                            fileURL: liveVideoURL,
                            fileName: liveName,
                            fileCreatedAt: export.erstellungsDatum,
                            fileModifiedAt: export.aenderungsDatum,
                            isFavorite: false,
                            livePhotoVideoId: nil,
                            checksumHex: videoSha1
                        )
                        liveVideoId = videoUpload.id
                    }
                }

                let uploadResult = try await apiClient.uploadAsset(
                    fileURL: export.dateiURL,
                    fileName: export.dateiname,
                    fileCreatedAt: export.erstellungsDatum,
                    fileModifiedAt: export.aenderungsDatum,
                    isFavorite: export.istFavorit,
                    livePhotoVideoId: liveVideoId,
                    checksumHex: sha1Hex
                )

                if uploadResult.isDuplicate {
                    duplikate += 1
                } else {
                    hochgeladen += 1
                }

                if let targetAlbumId {
                    do {
                        try await apiClient.addAssetsToAlbum(albumId: targetAlbumId, assetIds: [uploadResult.id])
                        insAlbumHinzugefuegt += 1
                    } catch {
                        fehlerMeldungen.append("\(export.dateiname): \(error.localizedDescription)")
                    }
                }
            } catch where error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                abgebrochen = true
                break
            } catch {
                fehlgeschlagen += 1
                let meldung = "\(kandidat.dateiname): \(error.localizedDescription)"
                fehlerMeldungen.append(meldung)
                AppLogger.upload.error("PocketAlbum import failed for \(kandidat.dateiname): \(error.localizedDescription)")
            }
        }

        let erledigt = abgebrochen ? (hochgeladen + duplikate + fehlgeschlagen) : kandidaten.count
        let zusammenfassung = PhoneImportZusammenfassung(
            hochgeladen: hochgeladen,
            duplikate: duplikate,
            insAlbumHinzugefuegt: insAlbumHinzugefuegt,
            fehlgeschlagen: fehlgeschlagen,
            abgebrochen: abgebrochen,
            fehlerMeldungen: fehlerMeldungen
        )

        if let fortschritt {
            let h = hochgeladen, d = duplikate, f = fehlgeschlagen
            await MainActor.run {
                fortschritt.aktualisiere(
                    erledigt: erledigt,
                    hochgeladen: h,
                    duplikate: d,
                    fehlgeschlagen: f,
                    aktuellerName: nil
                )
                fortschritt.beende(zusammenfassung: zusammenfassung)
            }
        }

        if zusammenfassung.hatAenderungen {
            await MainActor.run {
                NotificationCenter.default.post(name: .assetsDidChange, object: nil)
            }
        }

        return zusammenfassung
    }

    // MARK: - Upload aus PhotosPicker ohne Vollzugriff (Stufe 1)

    func ladePickerDateienHoch(
        _ dateien: [PhonePickerDateiQuelle],
        targetAlbumId: String?,
        fortschritt: PhoneImportFortschritt? = nil
    ) async -> PhoneImportZusammenfassung {
        var hochgeladen = 0
        var duplikate = 0
        var insAlbumHinzugefuegt = 0
        var fehlgeschlagen = 0
        var abgebrochen = false
        var fehlerMeldungen: [String] = []

        for (index, datei) in dateien.enumerated() {
            defer { datei.cleanup() }

            if Task.isCancelled {
                abgebrochen = true
                break
            }

            if let fortschritt {
                let h = hochgeladen, d = duplikate, f = fehlgeschlagen
                let dateiname = datei.dateiname
                await MainActor.run {
                    fortschritt.aktualisiere(
                        erledigt: index,
                        hochgeladen: h,
                        duplikate: d,
                        fehlgeschlagen: f,
                        aktuellerName: dateiname
                    )
                }
            }

            do {
                let sha1Hex = FileSHA1Hasher.sha1Hex(url: datei.dateiURL)
                if let sha1Hex,
                   let existingAssetId = try await pruefeEinzelDuplikat(id: datei.id, sha1Hex: sha1Hex) {
                    duplikate += 1
                    if let targetAlbumId {
                        do {
                            try await apiClient.addAssetsToAlbum(albumId: targetAlbumId, assetIds: [existingAssetId])
                            insAlbumHinzugefuegt += 1
                        } catch {
                            fehlerMeldungen.append("\(datei.dateiname): \(error.localizedDescription)")
                        }
                    }
                    continue
                }

                let uploadResult = try await apiClient.uploadAsset(
                    fileURL: datei.dateiURL,
                    fileName: datei.dateiname,
                    fileCreatedAt: datei.erstellungsDatum,
                    fileModifiedAt: datei.aenderungsDatum,
                    isFavorite: false,
                    livePhotoVideoId: nil,
                    checksumHex: sha1Hex
                )

                if uploadResult.isDuplicate {
                    duplikate += 1
                } else {
                    hochgeladen += 1
                }

                if let targetAlbumId {
                    do {
                        try await apiClient.addAssetsToAlbum(albumId: targetAlbumId, assetIds: [uploadResult.id])
                        insAlbumHinzugefuegt += 1
                    } catch {
                        fehlerMeldungen.append("\(datei.dateiname): \(error.localizedDescription)")
                    }
                }
            } catch where error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                abgebrochen = true
                break
            } catch {
                fehlgeschlagen += 1
                fehlerMeldungen.append("\(datei.dateiname): \(error.localizedDescription)")
                AppLogger.upload.error("PocketAlbum quick pick upload failed for \(datei.dateiname): \(error.localizedDescription)")
            }
        }

        let erledigt = abgebrochen ? (hochgeladen + duplikate + fehlgeschlagen) : dateien.count
        let zusammenfassung = PhoneImportZusammenfassung(
            hochgeladen: hochgeladen,
            duplikate: duplikate,
            insAlbumHinzugefuegt: insAlbumHinzugefuegt,
            fehlgeschlagen: fehlgeschlagen,
            abgebrochen: abgebrochen,
            fehlerMeldungen: fehlerMeldungen
        )

        if let fortschritt {
            let h = hochgeladen, d = duplikate, f = fehlgeschlagen
            await MainActor.run {
                fortschritt.aktualisiere(
                    erledigt: erledigt,
                    hochgeladen: h,
                    duplikate: d,
                    fehlgeschlagen: f,
                    aktuellerName: nil
                )
                fortschritt.beende(zusammenfassung: zusammenfassung)
            }
        }

        if zusammenfassung.hatAenderungen {
            await MainActor.run {
                NotificationCenter.default.post(name: .assetsDidChange, object: nil)
            }
        }

        return zusammenfassung
    }

    private func pruefeEinzelDuplikat(id: String, sha1Hex: String) async throws -> String? {
        let results = try await apiClient.checkBulkUpload(
            assets: [AssetBulkUploadCheckItem(id: id, checksum: sha1Hex)]
        )
        guard let treffer = results.first(where: { $0.id == id }),
              treffer.action == "reject",
              let assetId = treffer.assetId,
              treffer.isTrashed != true else {
            return nil
        }
        return assetId
    }
}
