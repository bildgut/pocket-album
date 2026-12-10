import Foundation

extension ImmichAPIClient {
    // MARK: - Archive Download (/download/info & /download/archive)

    struct DownloadArchiveInfo: Codable, Sendable, Equatable {
        let assetIds: [String]
        let size: Int64
    }

    struct DownloadInfoResponse: Codable, Sendable, Equatable {
        let totalSize: Int64
        let archives: [DownloadArchiveInfo]
    }

    private struct DownloadInfoRequest: Encodable {
        var assetIds: [String]?
        var albumId: String?
    }

    private struct DownloadArchiveRequest: Encodable {
        let assetIds: [String]
    }

    /// Fragt beim Server an, in welche Teilarchive ein ZIP-Download für die angegebenen
    /// `assetIds` oder das `albumId` aufgeteilt wird (`POST /api/download/info`).
    func getDownloadInfo(assetIds: [String]? = nil, albumId: String? = nil) async throws -> DownloadInfoResponse {
        let url = baseURL.appending(path: "api/download/info")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(DownloadInfoRequest(assetIds: assetIds, albumId: albumId))

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode(DownloadInfoResponse.self, from: data)
    }

    /// Lädt ein einzelnes ZIP-Teilarchiv direkt in `destinationURL` (`POST /api/download/archive`),
    /// gestreamt auf die Platte ohne RAM-Spike.
    func downloadArchiveChunkToFile(assetIds: [String], destinationURL: URL) async throws {
        let url = baseURL.appending(path: "api/download/archive")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(DownloadArchiveRequest(assetIds: assetIds))

        let (tempURL, response) = try await downloadSession.download(for: request)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
    }

    /// Berechnet die Zieldateinamen für 1 bis N Teilarchive (`Name.zip` bzw. `Name-1.zip`, `Name-2.zip`).
    nonisolated static func archiveDestinationURLs(baseURL: URL, count: Int) -> [URL] {
        guard count > 1 else { return [baseURL] }
        let directory = baseURL.deletingLastPathComponent()
        let ext = baseURL.pathExtension.isEmpty ? "zip" : baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent
        return (1...count).map { index in
            directory.appendingPathComponent("\(stem)-\(index).\(ext)")
        }
    }

    /// Lädt eine Auswahl von Assets oder ein ganzes Album als ZIP-Archiv(e) herunter.
    /// Liefert die geschriebenen Datei-URLs zurück.
    @discardableResult
    func downloadArchive(
        assetIds: [String]? = nil,
        albumId: String? = nil,
        baseDestinationURL: URL
    ) async throws -> [URL] {
        let info = try await getDownloadInfo(assetIds: assetIds, albumId: albumId)
        let chunks: [DownloadArchiveInfo]
        if !info.archives.isEmpty {
            chunks = info.archives.filter { !$0.assetIds.isEmpty }
        } else if let assetIds, !assetIds.isEmpty {
            chunks = [DownloadArchiveInfo(assetIds: assetIds, size: 0)]
        } else {
            chunks = []
        }
        guard !chunks.isEmpty else { return [] }

        let destinations = Self.archiveDestinationURLs(baseURL: baseDestinationURL, count: chunks.count)
        var written: [URL] = []
        for (chunk, dest) in zip(chunks, destinations) {
            try await downloadArchiveChunkToFile(assetIds: chunk.assetIds, destinationURL: dest)
            written.append(dest)
        }
        return written
    }

    // MARK: - Stacks

    /// Stapel-Metadaten aus den monatlichen Timeline-Buckets (versteckte Stack-Kinder und gestapelte Titelbilder).
    struct TimelineStapelMonatsInfo: Sendable {
        let versteckteKindIds: Set<String>
        let gestapelteTitelbildIds: Set<String>
    }

    /// Ermittelt anhand der Monats-Buckets, welche Asset-IDs untergeordnete Stack-Kinder sind
    /// und welche Titelbilder zu einem Stapel gehören.
    func ladeStapelInfoFuerMonate(_ monate: [String]) async -> TimelineStapelMonatsInfo {
        var alleMitStack = Set<String>()
        var alleOhneStack = Set<String>()
        var gestapelteTitelbildIds = Set<String>()

        for monat in monate {
            guard let mitStack = await ladeTimelineBucketStapelEintrag(monat: monat, withStacked: true),
                  let ohneStack = await ladeTimelineBucketStapelEintrag(monat: monat, withStacked: false)
            else { continue }

            alleMitStack.formUnion(mitStack.ids)
            alleOhneStack.formUnion(ohneStack.ids)
            gestapelteTitelbildIds.formUnion(mitStack.gestapelteIds)
        }

        return TimelineStapelMonatsInfo(
            versteckteKindIds: alleOhneStack.subtracting(alleMitStack),
            gestapelteTitelbildIds: gestapelteTitelbildIds
        )
    }

    private func ladeTimelineBucketStapelEintrag(
        monat: String,
        withStacked: Bool
    ) async -> (ids: [String], gestapelteIds: Set<String>)? {
        guard var components = URLComponents(
            url: baseURL.appending(path: "api/timeline/bucket"),
            resolvingAgainstBaseURL: false
        ) else { return nil }

        components.queryItems = [
            URLQueryItem(name: "size", value: "MONTH"),
            URLQueryItem(name: "timeBucket", value: monat),
            URLQueryItem(name: "visibility", value: "timeline"),
            URLQueryItem(name: "isTrashed", value: "false"),
            URLQueryItem(name: "withStacked", value: withStacked ? "true" : "false")
        ]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)

        do {
            let (data, response) = try await performData(for: request, retryClass: .freely)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200,
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ids = dict["id"] as? [String]
            else { return nil }

            var gestapelteIds = Set<String>()
            if withStacked, let stacks = dict["stack"] as? [Any] {
                for (index, eintrag) in stacks.enumerated() where index < ids.count {
                    if eintrag is [Any] {
                        gestapelteIds.insert(ids[index])
                    }
                }
            }
            return (ids, gestapelteIds)
        } catch {
            return nil
        }
    }

    /// Liefert alle Asset-IDs eines Stapels anhand seines Titelbildes (`primaryAssetId`)
    /// mit Fallback auf `[primaryAssetId]`, falls die Abfrage fehlschlägt oder leer bleibt.
    func getStackAssetIds(primaryAssetId: String) async -> [String] {
        guard var components = URLComponents(
            url: baseURL.appending(path: "api/stacks"),
            resolvingAgainstBaseURL: false
        ) else { return [primaryAssetId] }

        components.queryItems = [URLQueryItem(name: "primaryAssetId", value: primaryAssetId)]
        guard let url = components.url else { return [primaryAssetId] }

        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)

        do {
            let (data, response) = try await performData(for: request, retryClass: .freely)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return [primaryAssetId]
            }
            let stacks = try jsonDecoder.decode([Stack].self, from: data)
            let ids = stacks.flatMap { $0.assets.map(\.id) }
            guard !ids.isEmpty else { return [primaryAssetId] }

            var gesehen = Set<String>()
            var ergebnis: [String] = []
            for id in [primaryAssetId] + ids where gesehen.insert(id).inserted {
                ergebnis.append(id)
            }
            return ergebnis
        } catch {
            return [primaryAssetId]
        }
    }

    /// Retrieve all stacks (series) from Immich
    func getStacks() async throws -> [Stack] {
        let url = baseURL.appending(path: "api/stacks")
        var request = URLRequest(url: url)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode([Stack].self, from: data)
    }

    /// Create a new stack with `assetIds`, where `primaryAssetId` is the cover.
    /// POST /api/stacks  { "assetIds": [...] }
    /// Returns the newly created stack id.
    func createStack(primaryAssetId: String, childAssetIds: [String]) async throws -> String {
        let url = baseURL.appending(path: "api/stacks")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        // Immich expects all asset ids in one flat array; the first becomes primary
        let allIds = [primaryAssetId] + childAssetIds
        let body: [String: Any] = ["assetIds": allIds]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .onlyUnsent)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...201).contains(statusCode) else {
            throw APIError.httpError(statusCode)
        }

        struct StackResponse: Decodable { let id: String }
        let result = try jsonDecoder.decode(StackResponse.self, from: data)
        return result.id
    }

    /// Delete a stack by its ID (unstacks the assets, leaves files intact).
    /// DELETE /api/stacks/{id}
    func deleteStack(stackId: String) async throws {
        let url = baseURL.appending(path: "api/stacks/\(stackId)")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        applyAuthHeaders(to: &request)

        let (_, response) = try await performData(for: request, retryClass: .onlyUnsent)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            throw APIError.httpError(statusCode)
        }
    }

    /// Update the primary asset of a stack.
    /// PUT /api/stacks/{id} { "primaryAssetId": "..." }
    func updateStackPrimary(stackId: String, primaryAssetId: String) async throws {
        let url = baseURL.appending(path: "api/stacks/\(stackId)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        let body: [String: Any] = ["primaryAssetId": primaryAssetId]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            throw APIError.httpError(statusCode)
        }
    }
}
