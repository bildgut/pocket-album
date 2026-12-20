import Foundation

extension ImmichAPIClient {
    // MARK: - Albums

    func getAlbums() async throws -> [Album] {
        let url = baseURL.appending(path: "api/albums")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode([Album].self, from: data)
    }

    /// Liefert alle Alben, in denen das Asset mit der angegebenen ID enthalten ist.
    func getAlbumsForAsset(assetId: String) async throws -> [Album] {
        var components = URLComponents(url: baseURL.appending(path: "api/albums"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "assetId", value: assetId)]
        let request = makeRequest(url: components.url!)
        let (data, response) = try await performData(for: request, retryClass: .freely)
        // Wirft statt eine leere Liste zu melden: „In keinem Album" ist eine Aussage,
        // und aus einem HTTP-Fehler lässt sie sich nicht ableiten.
        //
        // Die Aufrufer benutzen das Ergebnis, um Albumzugehörigkeit zu **erhalten**:
        // `DuplicateActionService.mergeAlbums` nimmt den Keeper in die Alben der
        // Aussortierten auf, bevor diese gelöscht werden („ohne diesen Schritt verlöre
        // der Keeper jede Albumzugehörigkeit der Aussortierten"), und die beiden
        // Bild-Editoren merken sich die Alben vor der Bearbeitung. Eine
        // vorgetäuschte leere Liste lief dort still durch — das Album verlor sein Foto,
        // ohne dass etwas fehlschlug.
        //
        // Dass Werfen der erwartete Vertrag ist, zeigt der dritte Aufrufer:
        // `PhotoGridView.populateAlbumMembership` fängt einen Fehler ab und zeigt
        // „Alben nicht ladbar" — ein Zustand, der bisher nie eintreten konnte.
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard httpResponse.statusCode == 200 else {
            AppLogger.api.error("getAlbumsForAsset(\(assetId)) fehlgeschlagen (\(httpResponse.statusCode))")
            throw APIError.httpError(httpResponse.statusCode)
        }
        return try jsonDecoder.decode([Album].self, from: data)
    }

    func getSharedAlbums() async throws -> [Album] {
        var components = URLComponents(url: baseURL.appending(path: "api/albums"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "isShared", value: "true")
        ]
        let (data, response) = try await performData(for: makeRequest(url: components.url!), retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode([Album].self, from: data)
    }

    /// Alle Assets eines Albums mit EXIF.
    ///
    /// Die strukturierte Suche durchsucht ein Album unabhängig vom Eigentümer der Assets
    /// — bei geteilten Alben also auch die Fotos der anderen.
    func getAlbumAssets(albumId: String) async throws -> [Asset] {
        var filter = SearchFilter()
        filter.albumIds = .anyOf([albumId])
        filter.trashedAt = .isNull
        return try await searchAllAssets(filter: filter, withExif: true)
    }

    /// Asset IDs of an album — nothing else.
    ///
    /// Deliberately not `getAlbumAssets(albumId:)`: that one asks for `withExif: true`
    /// and decodes full `Asset` objects. The membership index only needs UUIDs, and it
    /// fetches every album in the library, so the wasted payload would be enormous.
    func getAlbumAssetIds(albumId: String) async throws -> [String] {
        var filter = SearchFilter()
        filter.albumIds = .anyOf([albumId])
        filter.trashedAt = .isNull
        return try await searchAllAssetIds(filter: filter)
    }

    func getAlbumDetail(id: String, fastFail: Bool = false) async throws -> AlbumDetail {
        let url = baseURL.appending(path: "api/albums/\(id)")
        var request = makeRequest(url: url)
        if fastFail {
            request.timeoutInterval = 3
        }
        let (data, _) = try await performData(
            for: request,
            retryClass: .freely,
            maxAttempts: fastFail ? 1 : 3
        )
        var detail = try jsonDecoder.decode(AlbumDetail.self, from: data)
        
        if detail.assets.isEmpty && detail.assetCount > 0 {
            detail.assets = try await getAlbumAssets(albumId: id)
        }
        
        return detail
    }

    /// Setzt das Cover-Asset eines Albums (Immich Server ≥ v2.6.0)
    /// PATCH /api/albums/{albumId}   body: { "albumThumbnailAssetId": "<assetId>" }
    func setAlbumCover(albumId: String, assetId: String) async throws {
        let url = baseURL.appending(path: "api/albums/\(albumId)")
        var request = makeRequest(url: url, method: "PATCH", contentType: "application/json")
        let body = ["albumThumbnailAssetId": assetId]
        request.httpBody = try jsonEncoder.encode(body)

        // Die Antwort wurde hier verworfen — damit konnte der Aufruf gar nicht
        // scheitern. Das Kontextmenü „Als Album-Cover setzen" fängt einen Fehler
        // ausdrücklich ab und meldete bei Ablehnung trotzdem Erfolg: Die
        // Albumliste lud neu und zeigte weiter das alte Cover, ohne Fehler und
        // ohne Logzeile. Erreichbar mit 403 bei einem geteilten Album und mit 400
        // bei einer Aufnahme, die dem Album nicht angehört.
        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("setAlbumCover(\(albumId), \(assetId)) fehlgeschlagen (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
    }

    /// Alle verfügbaren Tags von der Immich-Instanz laden (Immich Server ≥ v2.6.0)
    /// GET /api/tags
    func getTags() async throws -> [TagInfo] {
        let url = baseURL.appending(path: "api/tags")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode([TagInfo].self, from: data)
    }

    /// Legt einen Tag an — oder findet ihn, falls es ihn schon gibt — und liefert den
    /// Blatt-Tag des Pfads zurück.
    /// PUT /api/tags   body: { "tags": ["reise/berlin"] }
    ///
    /// Bewusst nicht `POST /api/tags`: Das verlangt `name` statt `value` (der Client
    /// schickte bis Sept. 2026 `value` und scheiterte damit an jedem Server) und lehnt
    /// seit v3.2.0 Schrägstriche im Namen ab. Der Upsert legt fehlende Elternteile an.
    @discardableResult
    func createTag(path: String) async throws -> TagInfo {
        guard let normalized = TagPath.normalized(path) else {
            throw APIError.operationFailed("Der Tag-Name ist leer.")
        }
        let url = baseURL.appending(path: "api/tags")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(["tags": [normalized]])

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...201).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let tag = try jsonDecoder.decode([TagInfo].self, from: data).first else {
            throw APIError.invalidResponse
        }
        return tag
    }

    /// Benennt einen Tag um; der Server ersetzt nur das letzte Pfadsegment und zieht
    /// die Pfade aller Kinder in derselben Transaktion nach.
    /// PUT /api/tags/{id}   body: { "name": "Paris" }   (ab Server v3.2.0)
    func renameTag(_ tag: TagInfo, to newName: String) async throws -> TagInfo {
        guard let name = TagPath.validatedName(newName) else {
            throw APIError.operationFailed("Ein Tag-Name darf nicht leer sein und keinen „/“ enthalten.")
        }
        let expected = TagPath.renamedValue(tag.value, to: name)
        guard expected != tag.value else { return tag }

        let url = baseURL.appending(path: "api/tags/\(tag.id)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(["name": name])

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...201).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let updated = try jsonDecoder.decode(TagInfo.self, from: data)
        // Vor v3.2.0 kennt `TagUpdateDto` nur `color`: 200 mit unverändertem Wert.
        guard updated.value != tag.value else {
            throw APIError.operationFailed(TagPath.renameUnsupportedMessage)
        }
        return updated
    }

    /// Hängt Tags an Assets.
    /// PUT /api/tags/{tagId}/assets   body: { "ids": [...assetIds] }
    func tagAssets(tagId: String, assetIds: [String]) async throws {
        guard !assetIds.isEmpty else { return }
        let url = baseURL.appending(path: "api/tags/\(tagId)/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(["ids": assetIds])

        let (_, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// Entfernt Tags von Assets.
    /// DELETE /api/tags/{tagId}/assets   body: { "ids": [...assetIds] }
    func untagAssets(tagId: String, assetIds: [String]) async throws {
        guard !assetIds.isEmpty else { return }
        let url = baseURL.appending(path: "api/tags/\(tagId)/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(["ids": assetIds])

        let (_, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// Alle Assets eines Tags, Unter-Tags eingeschlossen.
    /// POST /api/search/metadata   body: { "filter": { "tagIds": { "all": [tagId] }, … } }
    func getAssetsForTag(_ tagId: String) async throws -> [Asset] {
        var filter = SearchFilter()
        filter.tagIds = .allOf([tagId])
        filter.trashedAt = .isNull
        return try await searchAllAssets(filter: filter)
    }

    // MARK: - Album CRUD

    func createAlbum(name: String, description: String? = nil) async throws -> Album {
        let url = baseURL.appending(path: "api/albums")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        
        var body: [String: Any] = ["albumName": name]
        if let desc = description, !desc.isEmpty {
            body["description"] = desc
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse, (200...201).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode(Album.self, from: data)
    }

    func renameAlbum(id: String, name: String) async throws {
        try await updateAlbum(id: id, name: name, description: nil)
    }

    /// Aktualisiert Name und/oder Beschreibung eines Albums.
    /// PATCH /api/albums/{albumId}  body: { "albumName": "...", "description": "..." }
    func updateAlbum(id: String, name: String, description: String?) async throws {
        let url = baseURL.appending(path: "api/albums/\(id)")
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        var body: [String: Any] = ["albumName": name]
        // `nil` heißt **unverändert lassen**, ein leerer String heißt **löschen**.
        //
        // Zuvor wurde `nil` zu `""` — und damit löschte jedes Umbenennen die
        // Beschreibung mit: `renameAlbum` reicht `description: nil` durch, und der
        // einzige Aufrufer davon ist „Album umbenennen" in der Seitenleiste.
        //
        // Wer löschen will, schickt den leeren String ausdrücklich; genau das tut
        // `EditAlbumSheet`, wenn der Nutzer das Feld geleert hat.
        if let description {
            body["description"] = description.isEmpty ? NSNull() : description
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            if statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("updateAlbum(\(id)) abgelehnt: \(detail, privacy: .public)")
            }
            throw APIError.httpError(statusCode)
        }
        AppLogger.api.info("updateAlbum(\(id)): name='\(name)' description='\(description ?? "")'")
    }

    /// Pinnt oder löst ein Album serverseitig (`PATCH /api/albums/{id}`, ab Immich v4.0.0).
    func setAlbumPinned(id: String, isPinned: Bool) async throws {
        let url = baseURL.appending(path: "api/albums/\(id)")
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["isPinned": isPinned])

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            if statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("setAlbumPinned(\(id)) abgelehnt: \(detail, privacy: .public)")
            }
            throw APIError.httpError(statusCode)
        }
        AppLogger.api.info("setAlbumPinned(\(id)): isPinned=\(isPinned)")
    }

    /// Remove specific assets from an album without deleting the assets themselves.
    /// DELETE /api/albums/{albumId}/assets  body: { "ids": [...] }
    func removeAssetsFromAlbum(albumId: String, assetIds: [String]) async throws {
        guard !assetIds.isEmpty else { return }
        let url = baseURL.appending(path: "api/albums/\(albumId)/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["ids": assetIds])

        let (_, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse, (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        // See addAssetsToAlbum — same choke-point rationale.
        AlbumMembershipStore.shared.removeMembership(albumId: albumId, assetIds: assetIds)
    }

    func deleteAlbum(id: String) async throws {
        let url = baseURL.appending(path: "api/albums/\(id)")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        applyAuthHeaders(to: &request)

        let (_, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse, (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        AlbumMembershipStore.shared.removeAlbum(albumId: id)
    }
}
