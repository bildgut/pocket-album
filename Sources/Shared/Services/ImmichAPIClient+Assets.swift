import AVFoundation
import Foundation

extension ImmichAPIClient {
    // MARK: - Assets

    /// Alles, was in den letzten `lastDays` Tagen hochgeladen wurde, nach Upload-Datum
    /// (`createdAt`) sortiert statt nach Aufnahmedatum.
    func getRecentlyUploadedAssets(lastDays: Int = 30) async throws -> [Asset] {
        let startPeriod = Calendar.current.date(byAdding: .day, value: -lastDays, to: Date())!
        var filter = SearchFilter()
        filter.createdAt = .onOrAfter(startPeriod)
        filter.trashedAt = .isNull
        let assets = try await searchAllAssets(filter: filter, withExif: true)
        return assets.sorted {
            ($0.createdAt ?? $0.fileCreatedAt) > ($1.createdAt ?? $1.fileCreatedAt)
        }
    }

    /// Fetch full asset detail including exifInfo
    func getAssetDetail(id: String) async throws -> Asset {
        let url = baseURL.appending(path: "api/assets/\(id)")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode(Asset.self, from: data)
    }

    /// Server-side liveness of a single asset, used by deletion reconciliation.
    enum AssetServerState: Equatable {
        case alive
        case trashed
        /// Permanently gone (or inaccessible) — the server answers 400/404/410
        /// for unknown asset IDs.
        case deleted
    }

    /// Check whether an asset still exists on the server before trusting a
    /// paginated-sweep miss. The sweep can skip rows when the dataset mutates
    /// mid-sweep, so reconciliation must confirm each miss individually.
    func fetchAssetServerState(id: String) async throws -> AssetServerState {
        try await fetchAssetForVerification(id: id).state
    }

    /// Wie `fetchAssetServerState`, liefert zusätzlich das dekodierte Asset — der
    /// Löschabgleich braucht aus derselben Antwort auch die `checksum`.
    /// - Returns: `asset` ist `nil`, wenn der Server das Asset nicht kennt.
    func fetchAssetForVerification(id: String) async throws -> (state: AssetServerState, asset: Asset?) {
        let url = baseURL.appending(path: "api/assets/\(id)")
        let (data, response) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        switch httpResponse.statusCode {
        case 200:
            let asset = try jsonDecoder.decode(Asset.self, from: data)
            return (asset.isTrashed ? .trashed : .alive, asset)
        case 400, 404, 410:
            return (.deleted, nil)
        default:
            throw APIError.httpError(httpResponse.statusCode)
        }
    }

    /// Eine Seite der ganzen Mediathek (ohne Papierkorb), mit EXIF — für den
    /// Sync-Sweep, das Nachladen im Raster und die EXIF-Reparatur.
    ///
    /// Seit Immich v3.2 über die strukturierte Suche; die Seitennummer übersetzt
    /// ``pagedSearch(filter:page:size:withExif:)``. Dieselben Standards wie die alte
    /// flache Suche: nur `trashedAt: null`, keine Sichtbarkeitsbedingung (die alte nahm
    /// alles außer `locked`).
    func searchAssets(page: Int = 1, size: Int = 200) async throws -> AssetPage {
        var filter = SearchFilter()
        filter.trashedAt = .isNull
        return try await pagedSearch(filter: filter, page: page, size: size, withExif: true)
    }

    /// Eine Seite der strukturierten Suche nach Seitennummer, im Format der alten
    /// flachen Suche (`nextPage` gesetzt, solange es weitergeht).
    ///
    /// Der Cursor der neuen Form ist ein verpackter Offset (``SearchCursor``). Liefert
    /// der Server einen anderen `nextCursor` als den für die nächste Seite erwarteten,
    /// bricht der Abruf ab — sonst blätterte die Seitenlogik still an falscher Stelle
    /// weiter, und der Sweep hielte fehlende Seiten für gelöschte Assets.
    ///
    /// Antworten ohne `nextCursor`, aber mit `nextPage` (Testattrappen der alten Form)
    /// gelten weiter.
    private func pagedSearch(filter: SearchFilter, page: Int, size: Int, withExif: Bool) async throws -> AssetPage {
        let query = AssetSearchQuery(
            filter: filter,
            orderBy: SearchOrder(field: .fileCreatedAt, direction: .desc),
            cursor: SearchCursor.forPage(page, size: size),
            size: size,
            withExif: withExif
        )
        let result = try await searchAssets(query: query)
        let hasMore: Bool
        if let next = result.nextCursor, !next.isEmpty {
            guard next == SearchCursor.forOffset(page * size) else {
                AppLogger.api.error("Suchcursor unerwartet: \(next, privacy: .public) statt Offset \(page * size)")
                throw APIError.operationFailed("Der Server blättert anders als erwartet (Suchcursor). Abgleich abgebrochen.")
            }
            hasMore = true
        } else {
            hasMore = result.nextPage.map { !$0.isEmpty } ?? false
        }
        return AssetPage(
            items: result.items,
            total: result.total,
            count: result.count,
            nextPage: hasMore ? String(page + 1) : nil,
            nextCursor: result.nextCursor
        )
    }

    /// Fetch archived assets using Immich v2.5+ timeline API.
    /// Uses `visibility=ARCHIVE` filter and parses columnar bucket responses.
    func searchArchivedAssets() async throws -> [Asset] {
        // Try visibility=ARCHIVE on timeline/buckets first
        let buckets: [TimelineBucket] = try await fetchArchiveBuckets()

        if buckets.isEmpty {
            AppLogger.api.info("No archive buckets found")
            return []
        }

        let totalCount = buckets.map(\.count).reduce(0, +)
        AppLogger.api.info("Found \(buckets.count) archive buckets, \(totalCount) total assets")

        // Fetch each bucket's columnar data and extract archived assets
        var allAssets: [Asset] = []
        var isDiagnosticLogged = false

        for bucket in buckets {
            let assets = try await fetchBucketAssets(timeBucket: bucket.timeBucket, visibility: "archive")

            // Diagnostic: dump visibility values from first bucket
            if !isDiagnosticLogged {
                isDiagnosticLogged = true
                let rawAssets = try await fetchBucketRawVisibility(timeBucket: bucket.timeBucket)
                AppLogger.api.info("Visibility values in first bucket: \(rawAssets)")
            }

            allAssets.append(contentsOf: assets)
        }

        AppLogger.api.info("Total archived assets loaded: \(allAssets.count)")
        return allAssets
    }

    private struct TimelineBucket: Decodable {
        let timeBucket: String
        let count: Int
    }

    /// Try to get archive-specific buckets, falling back to all buckets
    private func fetchArchiveBuckets() async throws -> [TimelineBucket] {
        // First try: visibility=ARCHIVE filter
        var components = URLComponents(url: baseURL.appending(path: "api/timeline/buckets"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "size", value: "MONTH"),
            URLQueryItem(name: "visibility", value: "archive")
        ]

        var request = URLRequest(url: components.url!)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
            let buckets = try jsonDecoder.decode([TimelineBucket].self, from: data)
            AppLogger.api.info("visibility=ARCHIVE filter worked, \(buckets.count) buckets")
            return buckets
        }

        // Second try: get ALL buckets (we'll filter by visibility column in each bucket)
        AppLogger.api.warning("visibility=ARCHIVE filter not supported, falling back to all buckets with client-side filter")
        components.queryItems = [
            URLQueryItem(name: "size", value: "MONTH")
        ]
        request = URLRequest(url: components.url!)
        applyAuthHeaders(to: &request)

        let (allData, allResponse) = try await performData(for: request, retryClass: .freely)
        guard let allHttp = allResponse as? HTTPURLResponse, allHttp.statusCode == 200 else {
            throw APIError.httpError((allResponse as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode([TimelineBucket].self, from: allData)
    }

    /// Fetch assets from a timeline bucket, parsing the columnar response format.
    /// If visibility filter is provided, only returns assets matching that visibility.
    private func fetchBucketAssets(timeBucket: String, visibility: String?) async throws -> [Asset] {
        var components = URLComponents(url: baseURL.appending(path: "api/timeline/bucket"), resolvingAgainstBaseURL: false)!
        var queryItems = [
            URLQueryItem(name: "size", value: "MONTH"),
            URLQueryItem(name: "timeBucket", value: timeBucket)
        ]
        if let visibility {
            queryItems.append(URLQueryItem(name: "visibility", value: visibility))
        }
        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            return []
        }

        return Self.parseBucketAssets(from: data, visibility: visibility)
    }

    /// Dekodiert die spaltenorientierte Antwort von `GET /api/timeline/bucket`.
    /// Verwendet `[Any]` + per-Zelle-Cast (`as? String` / `as? Int`), damit JSON-`null`
    /// (`NSNull`) einzelne Zellen zu `nil` macht statt ganze Spalten zu verlieren.
    static func parseBucketAssets(from data: Data, visibility: String?) -> [Asset] {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ids = dict["id"] as? [Any] else {
            return []
        }

        let visibilityCol    = dict["visibility"]    as? [Any] ?? []
        let fileCreatedAtCol = dict["fileCreatedAt"] as? [Any] ?? []
        let thumbhashCol     = dict["thumbhash"]     as? [Any] ?? []
        let isFavoriteCol    = dict["isFavorite"]    as? [Any] ?? []
        let isImageCol       = dict["isImage"]       as? [Any] ?? []
        let isTrashedCol     = dict["isTrashed"]     as? [Any] ?? []
        // Stack columns — present in Immich ≥ 1.118
        let stackIdCol       = dict["stackId"]       as? [Any] ?? []
        let stackCountCol    = dict["stackCount"]    as? [Any] ?? []

        var assets: [Asset] = []
        assets.reserveCapacity(ids.count)

        for i in 0..<ids.count {
            guard let id = ids[i] as? String, !id.isEmpty else { continue }

            let rowVisibility = i < visibilityCol.count ? (visibilityCol[i] as? String) : nil
            if let visibility, i < visibilityCol.count, rowVisibility != visibility {
                continue
            }

            let isArchived = rowVisibility == "archive"
            let createdAt  = (i < fileCreatedAtCol.count ? fileCreatedAtCol[i] as? String : nil) ?? ""
            let isImage    = (i < isImageCol.count ? isImageCol[i] as? Bool : nil) ?? true
            let isFavorite = (i < isFavoriteCol.count ? isFavoriteCol[i] as? Bool : nil) ?? false
            let thumbhash  = i < thumbhashCol.count ? thumbhashCol[i] as? String : nil
            let isTrashed  = (i < isTrashedCol.count ? isTrashedCol[i] as? Bool : nil) ?? false
            let stackId    = i < stackIdCol.count ? stackIdCol[i] as? String : nil
            let stackCount = i < stackCountCol.count ? stackCountCol[i] as? Int : nil

            let asset = Asset(
                id: id,
                type: isImage ? .image : .video,
                originalFileName: "",
                fileCreatedAt: createdAt,
                fileModifiedAt: createdAt,
                isFavorite: isFavorite,
                isArchived: isArchived,
                thumbhash: thumbhash,
                isTrashed: isTrashed,
                stackId: stackId,
                stackCount: stackCount
            )
            assets.append(asset)
        }

        return assets
    }

    /// Diagnostic: fetch raw visibility values from a bucket
    private func fetchBucketRawVisibility(timeBucket: String) async throws -> [String: Int] {
        var components = URLComponents(url: baseURL.appending(path: "api/timeline/bucket"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "size", value: "MONTH"),
            URLQueryItem(name: "timeBucket", value: timeBucket)
        ]

        var request = URLRequest(url: components.url!)
        applyAuthHeaders(to: &request)

        let (data, _) = try await performData(for: request, retryClass: .freely)
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let visCol = dict["visibility"] as? [Any] else {
            return ["NO_VISIBILITY_COL": 0]
        }

        var counts: [String: Int] = [:]
        for v in visCol {
            let key = "\(v)"
            counts[key, default: 0] += 1
        }
        return counts
    }

    /// Eine Seite der seit `updatedAfter` geänderten Assets, **einschließlich
    /// Papierkorb** (Löschen ändert `updatedAt`) — für den Delta-Abgleich des Pollings.
    ///
    /// Wie die alte flache Suche: `updatedAt >= updatedAfter` (`updatedAfter` war
    /// `>=`), `withDeleted: true` ⇒ keine Papierkorb-Bedingung, mit EXIF.
    func searchAssets(updatedAfter: Date, page: Int = 1, size: Int = 1000) async throws -> AssetPage {
        var filter = SearchFilter()
        filter.updatedAt = .onOrAfter(updatedAfter)
        return try await pagedSearch(filter: filter, page: page, size: size, withExif: true)
    }

    /// Get asset counts from server statistics
    func getAssetStatistics() async throws -> AssetStatistics {
        let url = baseURL.appending(path: "api/assets/statistics")
        let (data, response) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode(AssetStatistics.self, from: data)
    }

    // MARK: - URLs (sync, for Nuke image loading)

    func thumbnailURL(assetId: String, size: ThumbnailSize = .thumbnail) -> URL {
        thumbnailURL(assetId: assetId, size: size, edited: editedAssets.contains(assetId))
    }

    /// Dieselbe URL mit ausdrücklich gewählter Fassung — für die Cache-Räumung, die
    /// beide Schlüssel treffen muss, und für die Wartelogik nach einer Bearbeitung.
    func thumbnailURL(assetId: String, size: ThumbnailSize, edited: Bool) -> URL {
        let base = assetBase()
        if let baseString = base.string, Self.isSimpleURLToken(assetId) {
            let suffix = edited ? "&edited=true" : ""
            if let fastURL = URL(string: "\(baseString)/\(assetId)/thumbnail?size=\(size.rawValue)\(suffix)") {
                return fastURL
            }
        }
        var items = [URLQueryItem(name: "size", value: size.rawValue)]
        if edited { items.append(URLQueryItem(name: "edited", value: "true")) }
        return base.url.appending(path: "\(assetId)/thumbnail").appending(queryItems: items)
    }

    func originalURL(assetId: String) -> URL {
        assetBasePath.appending(path: "\(assetId)/original")
    }

    /// Lädt Thumbnail- oder Vorschau-Daten authentifiziert über die bestehende Session.
    func downloadThumbnailData(assetId: String, size: ThumbnailSize = .preview) async throws -> Data {
        let url = thumbnailURL(assetId: assetId, size: size)
        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)
        let (data, response) = try await performData(for: request, retryClass: .freely)
        if let httpResponse = response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            throw APIError.httpError(httpResponse.statusCode)
        }
        return data
    }

    /// Die Volldarstellung fürs **Anzeigen** — `edited=true` nur, wenn das Asset
    /// wirklich bearbeitet ist (genau wie ``thumbnailURL(assetId:size:)``).
    ///
    /// **Nicht bedingungslos `edited=true` anhängen.** Die Annahme, Immich falle bei
    /// einem unbearbeiteten Asset auf das Original zurück, ist falsch: Am 06.09.2026
    /// gemessen lieferte derselbe Beschnitt unter `original` 1.628.073 Bytes mit
    /// `Orientation`, `{Exif}`, `{GPS}` und `{TIFF}` — unter `original?edited=true`
    /// dagegen 969.636 Bytes **ohne Orientierung und ohne jede Metadatengruppe**. Ein
    /// hochkant aufgenommenes iPhone-Foto erschien dadurch um 90° gedreht, während
    /// Immichs eigene Vorschau es richtig zeigte.
    ///
    /// Für Downloads und zum Bearbeiten bleibt ``originalURL(assetId:)`` richtig: Dort
    /// will man die unveränderte Datei.
    func originalDisplayURL(assetId: String) -> URL {
        let url = originalURL(assetId: assetId)
        guard editedAssets.contains(assetId) else { return url }
        return url.appending(queryItems: [URLQueryItem(name: "edited", value: "true")])
    }

    /// Alle Bild-URLs eines Assets, unter denen etwas im Nuke-Cache liegen kann —
    /// jeweils beide Fassungen. Wird ein Asset gerade erst als bearbeitet markiert,
    /// wechselt seine Kachel-URL; der Eintrag unter der alten bliebe sonst liegen und
    /// wäre nach einem Zurücksetzen der Bearbeitung wieder sichtbar.
    func cacheKeyURLs(assetId: String) -> [URL] {
        let original = originalURL(assetId: assetId)
        var urls: [URL] = [
            thumbnailURL(assetId: assetId, size: .thumbnail, edited: false),
            thumbnailURL(assetId: assetId, size: .thumbnail, edited: true),
            thumbnailURL(assetId: assetId, size: .preview, edited: false),
            thumbnailURL(assetId: assetId, size: .preview, edited: true),
            original,
            original.appending(queryItems: [URLQueryItem(name: "edited", value: "true")]),
        ]
        let canonical = canonicalBaseURL
        let current = baseURL
        if canonical != current {
            for u in urls {
                if let mapped = Self.rewriteOrigin(of: u, from: current, to: canonical), mapped != u {
                    urls.append(mapped)
                }
            }
        }
        return urls
    }

    /// Ersetzt Schema, Host, Port und Basis-Pfad einer Asset-URL von `sourceBase` auf
    /// `targetBase`, damit Nuke-Cache-Schlüssel über LAN- und Remote-URLs hinweg identisch
    /// bleiben (auch bei Subpfad-Reverse-Proxys).
    static func rewriteOrigin(of url: URL, from sourceBase: URL, to targetBase: URL) -> URL? {
        guard sourceBase != targetBase,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let sourceComponents = URLComponents(url: sourceBase, resolvingAgainstBaseURL: false),
              let targetComponents = URLComponents(url: targetBase, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == sourceComponents.scheme?.lowercased(),
              components.host?.lowercased() == sourceComponents.host?.lowercased(),
              components.port == sourceComponents.port else {
            return nil
        }

        let sourcePath = sourceComponents.path.hasSuffix("/") && sourceComponents.path.count > 1
            ? String(sourceComponents.path.dropLast())
            : sourceComponents.path
        let targetPath = targetComponents.path.hasSuffix("/") && targetComponents.path.count > 1
            ? String(targetComponents.path.dropLast())
            : targetComponents.path

        if !sourcePath.isEmpty && sourcePath != "/" {
            guard components.path == sourcePath || components.path.hasPrefix(sourcePath + "/") else {
                return nil
            }
            let suffix = String(components.path.dropFirst(sourcePath.count))
            components.path = (targetPath == "/" ? "" : targetPath) + suffix
        } else if !targetPath.isEmpty && targetPath != "/" {
            components.path = targetPath + (components.path.hasPrefix("/") ? components.path : "/\(components.path)")
        }

        components.scheme = targetComponents.scheme
        components.host = targetComponents.host
        components.port = targetComponents.port
        return components.url
    }

    func playbackURL(assetId: String) -> URL {
        assetBasePath.appending(path: "\(assetId)/video/playback")
    }

    /// Download the original asset file, streaming directly to disk to avoid RAM spikes.
    /// Returns the file data (read from the temp file) and the suggested filename.
    /// Using session.download() means the OS buffers to disk — a 4 GB video never
    /// fully enters process memory, preventing OOM crashes on large files.
    func downloadOriginal(assetId: String) async throws -> (data: Data, filename: String) {
        let url = originalURL(assetId: assetId)
        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)

        // Stream to a temp file — zero in-memory buffering of the full body
        let (tempURL, response) = try await downloadSession.download(for: request)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            throw APIError.httpError(httpResponse.statusCode)
        }

        // Extract filename from Content-Disposition header
        var filename = "\(assetId).jpg"
        if let httpResponse = response as? HTTPURLResponse,
           let disposition = httpResponse.value(forHTTPHeaderField: "Content-Disposition"),
           let range = disposition.range(of: "filename=\""),
           let endRange = disposition[range.upperBound...].range(of: "\"") {
            filename = String(disposition[range.upperBound..<endRange.lowerBound])
        } else if let suggestedName = response.suggestedFilename {
            filename = suggestedName
        }

        // Read from the temp file — only at this point does the data enter memory.
        // Callers that only write to disk (LocalFileCacheManager) should be refactored
        // to accept a URL instead; this keeps the existing (data, filename) API intact.
        let data = try Data(contentsOf: tempURL)
        return (data, filename)
    }

    /// Download the original asset file directly to a destination URL (zero RAM spike).
    /// Used by LocalFileCacheManager and „Original herunterladen" so large videos never
    /// enter process memory at all.
    /// Returns the suggested filename extracted from Content-Disposition.
    @discardableResult
    func downloadOriginalToFile(
        assetId: String,
        destinationURL: URL,
        onProgress: (@Sendable (_ bytesWritten: Int64, _ expectedBytes: Int64) -> Void)? = nil
    ) async throws -> String {
        let url = originalURL(assetId: assetId)
        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)

        let progressDelegate = onProgress.map { DownloadProgressDelegate(onProgress: $0) }
        let (tempURL, response) = try await downloadSession.download(for: request, delegate: progressDelegate)

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
            try? FileManager.default.removeItem(at: tempURL)
            throw APIError.httpError(httpResponse.statusCode)
        }

        var filename = "\(assetId).jpg"
        if let httpResponse = response as? HTTPURLResponse,
           let disposition = httpResponse.value(forHTTPHeaderField: "Content-Disposition"),
           let range = disposition.range(of: "filename=\""),
           let endRange = disposition[range.upperBound...].range(of: "\"") {
            filename = String(disposition[range.upperBound..<endRange.lowerBound])
        } else if let suggestedName = response.suggestedFilename {
            filename = suggestedName
        }

        // Remove any leftover file at the destination (e.g. from a previously
        // interrupted download) — moveItem does not overwrite automatically.
        try? FileManager.default.removeItem(at: destinationURL)
        // Move temp file to final destination (atomic, no copy)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        return filename
    }

    /// Lädt eine beliebige Asset-URL (Vorschau, abspielbare Fassung) direkt auf die
    /// Platte. Liefert den `Content-Type`, aus dem der Aufrufer die Endung bildet.
    ///
    /// - Parameter metrik: Bekommt die Messwerte des Versuchs — auch eines
    ///   gescheiterten, soweit URLSession welche geliefert hat. Nur für die Diagnose
    ///   des Offline-Laders; ohne sie läuft der Aufruf wie zuvor.
    @discardableResult
    func downloadToFile(
        url: URL,
        destinationURL: URL,
        metrik: (@Sendable (OfflineTransferMetrik) -> Void)? = nil
    ) async throws -> String? {
        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)
        let messer = metrik == nil ? nil : DownloadMetrikDelegate()
        defer { if let m = messer?.ergebnis { metrik?(m) } }
        let (tempURL, response) = try await downloadSession.download(for: request, delegate: messer)
        let http = response as? HTTPURLResponse
        if let http, http.statusCode != 200 {
            try? FileManager.default.removeItem(at: tempURL)
            throw APIError.httpError(http.statusCode)
        }
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        return http?.value(forHTTPHeaderField: "Content-Type")
    }

    // MARK: - Asset-Metadaten

    /// Liest einen Eintrag der freien Schlüssel/Wert-Ablage eines Assets.
    /// GET /api/assets/{id}/metadata → `[{key, value, updatedAt}]`
    ///
    /// Die Einträge kommen **nicht** mit `GET /api/assets/{id}` — immer hier lesen.
    /// - Returns: der `value` als JSON-Daten, `nil` ohne Eintrag dieses Schlüssels.
    func leseMetadatum(assetId: String, schluessel: String) async throws -> Data? {
        let url = baseURL.appending(path: "api/assets/\(assetId)/metadata")
        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard statusCode == 200 else { throw APIError.httpError(statusCode) }

        let eintraege = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        guard let wert = eintraege.first(where: { $0["key"] as? String == schluessel })?["value"] else {
            return nil
        }
        return try JSONSerialization.data(withJSONObject: wert)
    }

    /// Schreibt einen Eintrag. PUT /api/assets/{id}/metadata `{"items":[{key, value}]}`
    ///
    /// `wert` muss ein JSON-**Objekt** sein — der Server lehnt einen String mit 400 ab
    /// („expected record“). Deshalb wird er eingebettet, nicht als Text verschickt.
    func schreibeMetadatum(assetId: String, schluessel: String, wert: Data) async throws {
        let url = baseURL.appending(path: "api/assets/\(assetId)/metadata")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        let objekt = try JSONSerialization.jsonObject(with: wert)
        let body: [String: Any] = ["items": [["key": schluessel, "value": objekt]]]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else { throw APIError.httpError(statusCode) }
    }

    /// Entfernt einen Eintrag. DELETE /api/assets/{id}/metadata/{key}
    /// Ein fehlender Eintrag (404) ist das gewünschte Ergebnis, kein Fehler.
    func loescheMetadatum(assetId: String, schluessel: String) async throws {
        let url = baseURL.appending(path: "api/assets/\(assetId)/metadata/\(schluessel)")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        applyAuthHeaders(to: &request)

        let (_, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) || statusCode == 404 else {
            throw APIError.httpError(statusCode)
        }
    }

    // MARK: - Asset Mutations

    func addAssetsToAlbum(albumId: String, assetIds: [String]) async throws {
        let url = baseURL.appending(path: "api/albums/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let body: [String: Any] = ["albumIds": [albumId], "assetIds": assetIds]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        AppLogger.api.debug("addAssetsToAlbum: albumId=\(albumId) assetCount=\(assetIds.count)")

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        let responseText = String(data: data, encoding: .utf8) ?? "<no body>"
        AppLogger.api.debug("addAssetsToAlbum: status=\(statusCode) response=\(responseText)")
        guard let httpResponse = response as? HTTPURLResponse, (200...201).contains(httpResponse.statusCode) else {
            throw APIError.httpError(statusCode)
        }

        // Validate bulk operation response body for success
        struct AddAssetsResponse: Decodable {
            let success: Bool
            let error: String?
        }
        if let apiResponse = try? jsonDecoder.decode(AddAssetsResponse.self, from: data) {
            if !apiResponse.success {
                throw APIError.operationFailed(apiResponse.error ?? "unknown")
            }
        }

        // Write-through to the membership index. This sits in the networking layer on
        // purpose: it is the one choke point that none of the ~8 call sites can bypass,
        // so the cache cannot drift as new callers appear.
        AlbumMembershipStore.shared.addMembership(albumId: albumId, assetIds: assetIds)
    }

    func toggleFavorite(assetId: String, isFavorite: Bool, maxAttempts: Int = 3) async throws {
        let url = baseURL.appending(path: "api/assets/\(assetId)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let body = ["isFavorite": isFavorite]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .freely, maxAttempts: maxAttempts)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("toggleFavorite(\(assetId), \(isFavorite)) failed (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
        AppLogger.api.info("toggleFavorite(\(assetId), \(isFavorite)) → 200 OK")
    }

    func toggleArchive(assetId: String, isArchived: Bool, maxAttempts: Int = 3) async throws {
        let url = baseURL.appending(path: "api/assets/\(assetId)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let body: [String: String] = [
            "visibility": isArchived ? "archive" : "timeline"
        ]
        request.httpBody = try jsonEncoder.encode(body)

        let (data, resp) = try await performData(for: request, retryClass: .freely, maxAttempts: maxAttempts)
        guard let httpResponse = resp as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("toggleArchive failed (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
    }

    // MARK: - Trash

    /// Soft-delete (force: false) moves to trash; hard-delete (force: true) permanently removes.
    func deleteAssets(ids: [String], force: Bool = false, maxAttempts: Int = 3) async throws {
        let url = baseURL.appending(path: "api/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let body: [String: Any] = ["ids": ids, "force": force]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await performData(for: request, retryClass: .onlyUnsent, maxAttempts: maxAttempts)
        guard let httpResponse = response as? HTTPURLResponse, (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// Fetch all trashed asset IDs via the timeline API
    /// (GET /api/timeline/buckets + /api/timeline/bucket with isTrashed=true).
    ///
    /// Die flache Metadatensuche ignoriert `isTrashed` und lieferte die ganze
    /// Mediathek. Die strukturierte Form (ab v3.2.0) könnte es mit
    /// `trashedAt: .isNotNull` — am Server nachgezählt: 40 591 gegenüber 40 588 hier,
    /// die Differenz sind `hidden`-Bewegtbild-Anteile. Sie bleibt trotzdem draußen:
    /// Die Suche liefert je Treffer das volle `AssetResponseDto` (grob 2 KB), bei
    /// 40 000 Einträgen also um 80 MB JSON; die Zeitleiste liefert hier nur die
    /// ID-Spalte.
    func getTrashIds() async throws -> [String] {
        var components = URLComponents(url: baseURL.appending(path: "api/timeline/buckets"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "size", value: "MONTH"),
            URLQueryItem(name: "isTrashed", value: "true")
        ]

        var request = URLRequest(url: components.url!)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let buckets = try jsonDecoder.decode([TimelineBucket].self, from: data)

        var allIds: [String] = []
        for bucket in buckets {
            allIds.append(contentsOf: try await fetchTrashBucketIds(timeBucket: bucket.timeBucket))
        }

        AppLogger.api.info("getTrashIds: \(allIds.count) trashed assets in \(buckets.count) buckets")
        return allIds
    }

    /// Fetch the id column of one trash timeline bucket (columnar response).
    private func fetchTrashBucketIds(timeBucket: String) async throws -> [String] {
        var components = URLComponents(url: baseURL.appending(path: "api/timeline/bucket"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "size", value: "MONTH"),
            URLQueryItem(name: "timeBucket", value: timeBucket),
            URLQueryItem(name: "isTrashed", value: "true")
        ]

        var request = URLRequest(url: components.url!)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            // A failed bucket must throw: silently returning [] would make the
            // SyncEngine trash reconcile purge assets that still exist on the server.
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ids = dict["id"] as? [String] else {
            return []
        }
        return ids
    }

    /// Restore specific assets from trash back to library.
    func restoreFromTrash(ids: [String]) async throws {
        let url = baseURL.appending(path: "api/trash/restore/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let body = ["ids": ids]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// Permanently delete all trashed assets.
    func emptyTrash() async throws {
        let url = baseURL.appending(path: "api/trash/empty")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyAuthHeaders(to: &request)

        let (_, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse, (200...204).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    // MARK: - Video Streaming

    /// Erzeugt ein `AVURLAsset` über `VideoStream` (`immich-stream://`) mit den aktiven Auth-Headern,
    /// damit Token/Key bei Redirects geschützt bleiben und selbstsignierte Zertifikate funktionieren.
    func makeVideoAsset(assetId: String) -> AVURLAsset {
        makeVideoAsset(assetId: assetId, streamSession: .shared)
    }

    /// Testbare Variante mit injizierbarer ``StreamSession``.
    func makeVideoAsset(assetId: String, streamSession: StreamSession) -> AVURLAsset {
        VideoStream.asset(
            url: playbackURL(assetId: assetId),
            headers: authHeaders,
            streamSession: streamSession
        )
    }
}

/// Gedrosselter `URLSessionDownloadDelegate` für Live-Fortschritt beim Streamen
/// großer Originale auf die Platte.
private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var lastEmitTime: CFAbsoluteTime = 0

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let isDone = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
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
            onProgress(totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Wird von `async download(for:delegate:)` direkt verarbeitet.
    }
}
