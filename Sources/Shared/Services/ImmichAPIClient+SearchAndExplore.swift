import Foundation

extension ImmichAPIClient {
    // MARK: - Search

    /// CLIP-Suche mit serverseitigem Filter und optionaler Cursor-Pagination
    /// (`POST /api/search/smart`).
    ///
    /// Ab Immich v4.0.0 (#32458) liefert die Antwort einen opaken `nextCursor`.
    /// Wenn `cursor == nil`, wird das Feld nicht kodiert — damit bleibt die Anfrage
    /// 100 % kompatibel zu Immich v3.2–v3.4.
    func smartSearchPage(
        query: String,
        filter: SearchFilter,
        cursor: String? = nil,
        size: Int
    ) async throws -> AssetPage {
        struct Body: Encodable {
            let query: String
            let filter: SearchFilter
            let cursor: String?
            let size: Int
        }
        let url = baseURL.appending(path: "api/search/smart")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(
            Body(query: query, filter: filter, cursor: cursor, size: min(max(size, 1), 1000))
        )

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard statusCode == 200 else {
            if statusCode == 400 {
                let detail = ImmichValidationError.parse(from: data) ?? String(decoding: data, as: UTF8.self)
                AppLogger.api.error("smartSearchPage abgelehnt: \(detail, privacy: .public)")
            }
            throw APIError.httpError(statusCode)
        }
        let page = try jsonDecoder.decode(AssetSearchResponse.self, from: data).assets
        AppLogger.api.info("smartSearchPage '\(query)' + Filter: \((page.items ?? []).count) Treffer, hasNext=\(page.nextCursor != nil)")
        return page
    }

    /// CLIP-Suche mit serverseitigem Filter (erste Seite).
    func smartSearch(query: String, filter: SearchFilter, size: Int) async throws -> [Asset] {
        try await smartSearchPage(query: query, filter: filter, cursor: nil, size: size).items ?? []
    }

    /// Alle Treffer eines Filters als volle Assets, über alle Seiten (ab Server v3.2.0).
    func searchAllAssets(filter: SearchFilter, withExif: Bool? = nil, withPeople: Bool? = nil) async throws -> [Asset] {
        var assets: [Asset] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await searchAssets(query: AssetSearchQuery(filter: filter, cursor: cursor, size: 1000, withExif: withExif, withPeople: withPeople))
            let items = page.items ?? []
            assets.append(contentsOf: items)
            cursor = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if items.isEmpty { cursor = nil }
            // Ein Server, der denselben Cursor wiederholt, ließe die Schleife endlos laufen.
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
            }
        } while cursor != nil
        return assets
    }

    /// Eine Seite der strukturierten Metadatensuche (ab Server v3.2.0).
    /// POST /api/search/metadata   body: { "filter": {…}, "cursor": …, "size": … }
    ///
    /// Weiterblättern über `AssetPage.nextCursor`; `nextPage` bleibt in dieser Form
    /// `nil`. Fallen der Filterform stehen an ``SearchFilter``.
    func searchAssets(query: AssetSearchQuery) async throws -> AssetPage {
        let url = baseURL.appending(path: "api/search/metadata")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(query)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            if statusCode == 400 {
                let detail = ImmichValidationError.parse(from: data) ?? String(decoding: data, as: UTF8.self)
                AppLogger.api.error("searchAssets(query:) abgelehnt: \(detail, privacy: .public)")
            }
            throw APIError.httpError(statusCode)
        }
        return try jsonDecoder.decode(AssetSearchResponse.self, from: data).assets
    }

    /// Alle Treffer eines Filters als schlanke `(id, ownerId)`-Paare, über alle Seiten.
    ///
    /// Für Mengenfragen (Spiegel-Abgleich), nicht für die Anzeige: Der Server liefert
    /// zwar volle `AssetResponseDto`s, dekodiert werden aber nur zwei Felder.
    /// `ownerId` ist Pflicht — die Suche umfasst auch Partner-Assets, und wer sie
    /// aussortieren muss, darf nicht raten.
    func searchAllAssetRefs(filter: SearchFilter) async throws -> [AssetRef] {
        var refs: [AssetRef] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            let url = baseURL.appending(path: "api/search/metadata")
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyAuthHeaders(to: &request)
            request.httpBody = try jsonEncoder.encode(AssetSearchQuery(filter: filter, cursor: cursor, size: 1000))

            let (data, response) = try await performData(for: request, retryClass: .freely)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
            }
            let page = try jsonDecoder.decode(AssetRefSearchResponse.self, from: data).assets
            refs.append(contentsOf: page.items)
            cursor = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if page.items.isEmpty { cursor = nil }
            // Ein Server, der denselben Cursor wiederholt, ließe die Schleife endlos laufen.
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
            }
        } while cursor != nil
        return refs
    }

    /// Alle Treffer eines Filters als volle Assets, aber nur die des Kontos `ownerId`.
    ///
    /// Die Suche umfasst Partner-Assets. Für die Anzeige eines Smart Albums sollen
    /// es dieselben Fotos sein, die der Spiegel hineinlegt — und der nimmt nur
    /// eigene. `Asset` kennt keinen Eigentümer, deshalb wird dieselbe Antwort ein
    /// zweites Mal als `AssetRef` gelesen; beide Listen haben dieselbe Reihenfolge.
    func searchAllOwnAssets(filter: SearchFilter, ownerId: String) async throws -> [Asset] {
        var own: [Asset] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            let url = baseURL.appending(path: "api/search/metadata")
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyAuthHeaders(to: &request)
            request.httpBody = try jsonEncoder.encode(AssetSearchQuery(filter: filter, cursor: cursor, size: 1000))

            let (data, response) = try await performData(for: request, retryClass: .freely)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
            }
            let assets = try jsonDecoder.decode(AssetSearchResponse.self, from: data).assets
            let refs = try jsonDecoder.decode(AssetRefSearchResponse.self, from: data).assets
            let items = assets.items ?? []
            guard items.count == refs.items.count else { throw APIError.invalidResponse }
            for (asset, ref) in zip(items, refs.items) where ref.ownerId == ownerId {
                own.append(asset)
            }
            cursor = refs.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if items.isEmpty { cursor = nil }
            // Ein Server, der denselben Cursor wiederholt, ließe die Schleife endlos laufen.
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
            }
        } while cursor != nil
        return own
    }

    /// Nur die IDs aller Treffer, über alle Seiten.
    ///
    /// Eigenes schlankes Dekodieren wie früher `IdOnlyPage`: Ein Eigentümer wird hier
    /// nicht gebraucht und darf deshalb auch nicht vorausgesetzt werden (anders als bei
    /// ``searchAllAssetRefs(filter:)``).
    func searchAllAssetIds(filter: SearchFilter) async throws -> [String] {
        struct IdOnlyPage: Decodable {
            struct Assets: Decodable {
                struct Item: Decodable { let id: String }
                let items: [Item]?
                let nextCursor: String?
            }
            let assets: Assets
        }
        var ids: [String] = []
        var cursor: String?
        var seenCursors = Set<String>()
        repeat {
            try Task.checkCancellation()
            let url = baseURL.appending(path: "api/search/metadata")
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyAuthHeaders(to: &request)
            request.httpBody = try jsonEncoder.encode(AssetSearchQuery(filter: filter, cursor: cursor, size: 1000))

            let (data, response) = try await performData(for: request, retryClass: .freely)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
            }
            let page = try jsonDecoder.decode(IdOnlyPage.self, from: data).assets
            let items = page.items ?? []
            ids.append(contentsOf: items.map(\.id))
            cursor = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if items.isEmpty { cursor = nil }
            // Ein Server, der denselben Cursor wiederholt, ließe die Schleife endlos laufen.
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
            }
        } while cursor != nil
        return ids
    }

    /// Werteliste für Such-Vorschläge.
    /// GET /api/search/suggestions?type=country|state|city|camera-model
    ///
    /// `country` und `state` schränken die Liste ein — `type=city&country=Japan`
    /// liefert nur japanische Städte (am Server nachgemessen am 12.09.2026).
    func searchSuggestions(type: String, country: String? = nil, state: String? = nil) async throws -> [String] {
        var components = URLComponents(url: baseURL.appending(path: "api/search/suggestions"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "type", value: type)]
        if let country { items.append(URLQueryItem(name: "country", value: country)) }
        if let state { items.append(URLQueryItem(name: "state", value: state)) }
        components.queryItems = items
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        // Der Server nimmt auch `null` in die Liste auf (Assets ohne den Wert).
        return try jsonDecoder.decode([String?].self, from: data).compactMap { $0 }
    }

    /// Anzahl der Treffer eines Filters, ohne Assets zu übertragen (~30 ms).
    /// POST /api/search/statistics   body: { "filter": {…} }  →  { "total": N }
    ///
    /// Nicht `AssetPage.total` nehmen: In der strukturierten Suche ist das nur die
    /// Größe der gelieferten Seite (nachgemessen: `size: 1` → `total: 1`).
    func searchStatistics(filter: SearchFilter) async throws -> Int {
        struct Koerper: Encodable { let filter: SearchFilter }
        struct Antwort: Decodable { let total: Int }

        let url = baseURL.appending(path: "api/search/statistics")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(Koerper(filter: filter))

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode(Antwort.self, from: data).total
    }

    /// ID des angemeldeten Kontos. GET /api/users/me
    func getMyUserId() async throws -> String {
        let url = baseURL.appending(path: "api/users/me")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct Me: Decodable { let id: String }
        return try jsonDecoder.decode(Me.self, from: data).id
    }

    /// Kennung des Kontos hinter dem Schlüssel, oder `nil`, wenn sie sich nicht
    /// ermitteln lässt.
    ///
    /// Zuerst `GET /api/users/me`; das verlangt aber `user.read`, und die Schlüssel,
    /// die das iOS-Onboarding anlegt, haben dieses Recht nicht. Dann die eigenen Alben
    /// (`isOwned=true` liefert nur Alben, die dem Konto gehören, `album.read` hat
    /// jeder Schlüssel dieser App) — deren `owner.id` ist das Konto. Wer weder das
    /// eine darf noch ein eigenes Album hat, bekommt `nil`: lieber keine Aussage als
    /// eine geratene, an der ein Löschen hängt.
    func kontoKennung() async -> String? {
        if let id = try? await getMyUserId() { return id }
        var components = URLComponents(url: baseURL.appending(path: "api/albums"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "isOwned", value: "true")]
        guard let (data, response) = try? await performData(for: makeRequest(url: components.url!), retryClass: .freely),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let alben = try? jsonDecoder.decode([Album].self, from: data) else { return nil }
        return alben.lazy.compactMap(\.owner?.id).first
    }

    /// Assets, deren Dateiname `originalFileName` enthält — höchstens `size`, auch aus
    /// dem Papierkorb. Die Aufrufer (Apple-Fotos-Abgleich) prüfen danach selbst per
    /// Datum und Kennung.
    ///
    /// Wie die alte flache Suche: `like` ist „enthält" ohne Groß-/Kleinschreibung und
    /// Akzente, `_` und `%` im Namen wirken als Platzhalter; keine
    /// Papierkorb-Bedingung (die alte schickte `withDeleted: true`).
    func searchByOriginalFilename(_ originalFileName: String, size: Int = 100) async throws -> [Asset] {
        var filter = SearchFilter()
        filter.originalFileName = .contains(originalFileName)
        return try await searchAssets(query: AssetSearchQuery(filter: filter, size: size)).items ?? []
    }

    // MARK: - People

    func getPerson(id: String) async throws -> Person {
        let url = baseURL.appending(path: "api/people/\(id)")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode(Person.self, from: data)
    }

    /// Alle Personen, serverseitig paginiert.
    ///
    /// Die frühere Fassung filterte versteckte Personen **clientseitig** heraus. Damit
    /// wäre „Verstecken" eine Einbahnstraße gewesen: die Person verschwände aus der App
    /// und ließe sich dort nie wieder hervorholen. Der Server kann das über `withHidden`
    /// korrekt, also übernimmt er es.
    func getPeople(withHidden: Bool = false) async throws -> [Person] {
        var all: [Person] = []
        var page = 1
        let pageSize = 1000

        while true {
            var components = URLComponents(
                url: baseURL.appending(path: "api/people"),
                resolvingAgainstBaseURL: false
            )
            components?.queryItems = [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "size", value: String(pageSize)),
                URLQueryItem(name: "withHidden", value: withHidden ? "true" : "false")
            ]
            guard let url = components?.url else { throw APIError.invalidResponse }

            let (data, antwort) = try await performData(for: makeRequest(url: url), retryClass: .freely)
            // Ohne `person.read` antwortet der Server 403 — vorher endete das als
            // Dekodierfehler, nicht von einem Netzfehler zu unterscheiden.
            if let status = (antwort as? HTTPURLResponse)?.statusCode, status == 401 || status == 403 {
                throw APIError.apiKeyLacksPermission("person.read")
            }
            let response = try jsonDecoder.decode(PeopleResponse.self, from: data)
            all.append(contentsOf: response.people)

            if response.hasNextPage != true || response.people.count < pageSize { break }
            page += 1
        }
        return all
    }

    /// Führt `sourceIds` in die Person `targetId` zusammen.
    ///
    /// Die Antwort trägt pro ID ein eigenes Ergebnis — Teilerfolge sind möglich und
    /// müssen ausgewertet werden.
    @discardableResult
    func mergePeople(into targetId: String, sourceIds: [String]) async throws -> [BulkIdResponse] {
        let url = baseURL.appending(path: "api/people/\(targetId)/merge")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["ids": sourceIds])

        let (data, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        // Ein leerer Body ist zulässig (nichts zusammengeführt). Ein *nicht leerer*, aber
        // unlesbarer Body wird bewusst nicht mehr zu `[]` verschluckt: der Aufrufer läse
        // daraus „alles erfolgreich, null Ergebnisse" und würde stillschweigend weder eine
        // Teilfehler-Meldung zeigen noch die Smart-Album-Regeln umschreiben.
        guard !data.isEmpty else { return [] }
        return try jsonDecoder.decode([BulkIdResponse].self, from: data)
    }

    /// Aktualisiert eine Person. Nur übergebene Felder werden gesendet.
    @discardableResult
    func updatePerson(
        id: String,
        name: String? = nil,
        birthDate: PersonBirthDateUpdate = .unchanged,
        isHidden: Bool? = nil,
        isFavorite: Bool? = nil
    ) async throws -> Person? {
        var body: [String: Any] = [:]
        // Bewusst nicht pauschal als NSNull() senden, solange Immich v3.2–v3.4 unterstützt wird:
        // `PersonUpdateDto.name` ist im v3.2-Zod-Schema noch nicht nullable (anders als `Album.description`).
        if let name { body["name"] = name }
        if let value = birthDate.jsonValue { body["birthDate"] = value }
        if let isHidden { body["isHidden"] = isHidden }
        if let isFavorite { body["isFavorite"] = isFavorite }
        guard !body.isEmpty else { return nil }

        let url = baseURL.appending(path: "api/people/\(id)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            if statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("updatePerson(\(id)) abgelehnt: \(detail, privacy: .public)")
            }
            throw APIError.httpError(statusCode)
        }
        return try? jsonDecoder.decode(Person.self, from: data)
    }

    /// Alle Assets, auf denen die Person erkannt ist.
    func getPersonAssets(id: String) async throws -> [Asset] {
        var filter = SearchFilter()
        filter.personIds = .allOf([id])
        filter.trashedAt = .isNull
        return try await searchAllAssets(filter: filter)
    }

    /// Bleibt als schmale Fassade über `updatePerson`, damit bestehende Aufrufer
    /// unverändert weiterlaufen.
    func renamePerson(id: String, name: String) async throws {
        try await updatePerson(id: id, name: name)
    }

    func personThumbnailURL(personId: String) -> URL {
        baseURL.appending(path: "api/people/\(personId)/thumbnail")
    }

    // MARK: - Memories

    /// Erinnerungen. GET /api/memories?for=YYYY-MM-DD&isSaved=…
    ///
    /// **Ohne Parameter liefert der Server alle** — auch längst abgelaufene und
    /// künftige (am 11.09.2026: 445, davon 10 für heute). Für die heutigen gehört
    /// `for` dazu, und zwar als **lokaler** Tag ohne Uhrzeit: Mit Uhrzeit antwortet
    /// der Server 400, und um 00:30 in Berlin ist in UTC noch gestern.
    func getMemories(for day: Date? = nil, isSaved: Bool? = nil, calendar: Calendar = .current) async throws -> [Memory] {
        var components = URLComponents(url: baseURL.appending(path: "api/memories"), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = []
        if let day { items.append(URLQueryItem(name: "for", value: Self.memoryDay(day, calendar: calendar))) }
        if let isSaved { items.append(URLQueryItem(name: "isSaved", value: isSaved ? "true" : "false")) }
        components.queryItems = items.isEmpty ? nil : items
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData)
        applyAuthHeaders(to: &request)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return try jsonDecoder.decode([Memory].self, from: data)
    }

    /// Der Kalendertag im Format `YYYY-MM-DD`, in der Zone des Kalenders.
    static func memoryDay(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Merkt eine Erinnerung oder nimmt das Merken zurück. Gemerkte löscht der Server
    /// nie. PUT /api/memories/{id}   body: { "isSaved": true }
    func setMemorySaved(id: String, isSaved: Bool) async throws {
        let url = baseURL.appending(path: "api/memories/\(id)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(["isSaved": isSaved])

        let (_, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    func updateMemory(
        id: String,
        isSaved: Bool? = nil,
        memoryAt: Date? = nil,
        seenAt: Date? = nil
    ) async throws {
        struct MemoryUpdateBody: Encodable {
            let isSaved: Bool?
            let memoryAt: String?
            let seenAt: String?
        }

        let url = baseURL.appending(path: "api/memories/\(id)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let body = MemoryUpdateBody(
            isSaved: isSaved,
            memoryAt: memoryAt.map { formatter.string(from: $0) },
            seenAt: seenAt.map { formatter.string(from: $0) }
        )
        request.httpBody = try jsonEncoder.encode(body)
        let (_, response) = try await performData(for: request, retryClass: .freely)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    // MARK: - Map

    func getMapMarkers() async throws -> [MapMarker] {
        let url = baseURL.appending(path: "api/map/markers")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode([MapMarker].self, from: data)
    }

    /// Alle Assets einer Stadt (exakter Vergleich, wie die alte flache Suche).
    func getAssetsForCity(_ city: String) async throws -> [Asset] {
        var filter = SearchFilter()
        filter.city = .equals(city)
        filter.trashedAt = .isNull
        return try await searchAllAssets(filter: filter)
    }


    // MARK: - Koordinaten

    /// Der Rumpf für beide Koordinaten-Endpunkte.
    ///
    /// `NSNull()` statt eines fehlenden Schlüssels ist hier tragend, nicht kosmetisch:
    /// `JSONSerialization` nimmt kein `[String: Any?]`, und ein nil-Wert fiele beim
    /// Aufbau des Dictionary einfach heraus. Aus „Koordinaten löschen" würde damit ein
    /// leeres PUT, das der Server mit 200 quittiert — das Rückgängigmachen bliebe
    /// wirkungslos und sähe trotzdem erfolgreich aus.
    private static func locationBody(latitude: Double?, longitude: Double?) -> [String: Any] {
        var body: [String: Any] = [:]
        if let latitude { body["latitude"] = latitude } else { body["latitude"] = NSNull() }
        if let longitude { body["longitude"] = longitude } else { body["longitude"] = NSNull() }
        return body
    }

    /// `PUT /api/assets/{id}` — setzt oder löscht die Koordinaten eines Assets.
    ///
    /// Für den Paar-Modus des GPS-Abgleichs, wo jede Aufnahme ihre eigene
    /// interpolierte Koordinate bekommt und der Sammel-Endpunkt deshalb nicht passt.
    ///
    /// - Parameters:
    ///   - latitude: `nil` sendet JSON-`null` und entfernt die Koordinate.
    ///   - longitude: dito.
    func updateAssetLocation(assetId: String, latitude: Double?, longitude: Double?) async throws {
        let url = baseURL.appending(path: "api/assets/\(assetId)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(
            withJSONObject: Self.locationBody(latitude: latitude, longitude: longitude))

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("updateAssetLocation(\(assetId)) fehlgeschlagen (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
    }

    /// `PUT /api/assets` (`AssetBulkUpdateDto`) — ein Koordinatenpaar für viele Assets.
    ///
    /// Für den Cluster-Modus (ein Median für die ganze Session) und fürs
    /// Rückgängigmachen (ein `null`-Paar für den ganzen Stapel).
    ///
    /// Antwortet mit **204 No Content** — ein `== 200` würde jeden erfolgreichen
    /// Aufruf als Fehler werten.
    func bulkUpdateAssetLocation(ids: [String], latitude: Double?, longitude: Double?) async throws {
        guard !ids.isEmpty else { return }

        var request = URLRequest(url: assetBasePath)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        var body = Self.locationBody(latitude: latitude, longitude: longitude)
        body["ids"] = ids
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("bulkUpdateAssetLocation(\(ids.count) Assets) fehlgeschlagen (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
    }

    /// `PUT /api/assets/{id}` — überträgt Nutzer-Metadaten auf ein Asset.
    ///
    /// Für die Duplikatsuche: Bevor ein Exemplar in den Papierkorb wandert, wird
    /// hierüber gerettet, was sonst mit ihm verschwände.
    ///
    /// Grenze, die die Oberfläche benennen muss: **Kamera-EXIF ist nicht
    /// schreibbar.** Hersteller, Modell, ISO, Objektiv und Blende leitet der Server
    /// beim Import aus der Datei ab; die Spalten nimmt kein Endpunkt entgegen.
    /// Übertragbar ist allein, was Immich als Nutzerdaten führt.
    ///
    /// Nur gesetzte Parameter landen im Body — ein leerer Body wäre eine Anfrage
    /// ohne Aussage und würde je nach Serverfassung als Fehler gewertet.
    func updateAssetMetadata(
        assetId: String,
        description: String? = nil,
        dateTimeOriginal: String? = nil,
        rating: Int? = nil
    ) async throws {
        var body: [String: Any] = [:]
        // Bewusst nicht pauschal als NSNull() senden, solange Immich v3.2–v3.4 unterstützt wird:
        // `UpdateAssetDto.description` ist im v3.2-Zod-Schema noch nicht nullable (anders als `Album.description`).
        if let description { body["description"] = description }
        if let dateTimeOriginal { body["dateTimeOriginal"] = dateTimeOriginal }
        if let rating { body["rating"] = rating }
        guard !body.isEmpty else { return }

        let url = baseURL.appending(path: "api/assets/\(assetId)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .onlyUnsent)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("updateAssetMetadata(\(assetId)) fehlgeschlagen (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
    }

    /// `PUT /api/assets/{id}` (`UpdateAssetDto.livePhotoVideoId`) — paart einen
    /// nachträglich hochgeladenen Videoteil mit seinem bereits vorhandenen Standbild.
    ///
    /// Gesetzt wird die Paarung am **Standbild**: Es trägt das Feld, das Video ist
    /// nur das Ziel. Andersherum entstünde ein Video, das auf ein Foto zeigt.
    ///
    /// Ausdrücklich einzeln, obwohl es hunderte Fotos betrifft: `AssetBulkUpdateDto`
    /// trägt `livePhotoVideoId` nicht — eine Bündelvariante gibt es nicht.
    func setzeLivePhotoVideo(standbildId: String, videoAssetId: String) async throws {
        let url = baseURL.appending(path: "api/assets/\(standbildId)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["livePhotoVideoId": videoAssetId])

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("setzeLivePhotoVideo(\(standbildId) → \(videoAssetId)) fehlgeschlagen (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
    }

    /// Was nach einer Drehung auf dem Server steht.
    struct AssetRotationResult {
        /// Der neue absolute Winkel, 0…<360.
        let angle: Double
        /// Ob das Asset danach überhaupt noch Bearbeitungen trägt. Bei `false` ist es
        /// wieder unbearbeitet und braucht kein `edited=true` mehr an seinen Bild-URLs.
        let hasEdits: Bool
    }

    /// Dreht das Asset um `delta` Grad weiter — **relativ**, nicht absolut.
    ///
    /// Der Endpunkt selbst kennt nur absolute Zustände und **ersetzt** die
    /// Bearbeitungsliste bei jedem Aufruf (am 06.09.2026 nachgemessen, siehe
    /// ``AssetEditPlan``). Wer hier zweimal 90° schickt, setzt zweimal 90° — das Foto
    /// dreht sich dann genau einmal und danach nie wieder. Deshalb wird der bestehende
    /// Zustand erst gelesen und fortgeschrieben.
    ///
    /// GET und PUT laufen bewusst dicht beieinander in einer Funktion: Zwischen beiden
    /// liegt ein Lese-Ändere-Schreibe-Fenster, das eine zweite gleichzeitige Bearbeitung
    /// überschreiben würde. Die UI verhindert das über `isRotating`.
    @discardableResult
    func rotateAsset(assetId: String, angle delta: Double) async throws -> AssetRotationResult {
        let url = baseURL.appending(path: "api/assets/\(assetId)/edits")

        // 1. Bestehende Bearbeitungen lesen. Die Antwort ist ein Objekt mit `edits`,
        //    kein nacktes Array.
        var getRequest = URLRequest(url: url)
        applyAuthHeaders(to: &getRequest)
        getRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        var bestehend: [[String: Any]] = []
        if let (data, response) = try? await performData(for: getRequest, retryClass: .freely),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let objekt = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let liste = objekt["edits"] as? [[String: Any]] {
            bestehend = liste
        } else {
            // Kein Grund abzubrechen: Ein Asset ohne Bearbeitungen ist der Normalfall,
            // und ältere Server kennen den Endpunkt womöglich nicht. Dann wird eben von
            // 0° aus gedreht.
            AppLogger.api.info("rotateAsset: bestehende Bearbeitungen nicht lesbar — es gilt 0°")
        }

        let neueListe = AssetEditPlan.rotating(by: delta, in: bestehend)
        let vorher = AssetEditPlan.currentRotation(in: bestehend)
        let nachher = AssetEditPlan.normalized(vorher + delta)

        // 2a. Zurück in der Ausgangslage: Die Bearbeitungen einzeln löschen.
        //     Ein leeres `edits`-Array lehnt der Server mit HTTP 400 ab (am 06.09.2026
        //     gemessen, als die vierte Drehung genau daran scheiterte) — „keine
        //     Bearbeitung" lässt sich also nicht setzen, nur löschen.
        if neueListe.isEmpty {
            // Zurück in der Ausgangslage. Zwei Sackgassen, beide am 06.09.2026 gemessen:
            // ein leeres `edits`-Array quittiert der Server mit HTTP 400, und
            // `DELETE /api/assets/edits/{editId}` gibt es gar nicht (404). Was geht, ist
            // `DELETE /api/assets/{id}/edits` → 204, danach meldet der Server `edits: []`.
            //
            // Das löscht **alle** Bearbeitungen des Assets — hier unbedenklich, weil
            // dieser Zweig nur läuft, wenn nach dem Zurückdrehen ohnehin nichts übrig
            // bliebe. Gäbe es noch Belichtung oder Beschnitt, wäre `neueListe` nicht leer
            // und der PUT unten würde sie mitschicken.
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            applyAuthHeaders(to: &request)
            let (data, resp) = try await performData(for: request, retryClass: .onlyUnsent)
            let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard (200...204).contains(statusCode) else {
                let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
                AppLogger.api.error("rotateAsset: Bearbeitungen löschen fehlgeschlagen (\(statusCode)): \(bodyStr)")
                throw APIError.httpError(statusCode)
            }
            AppLogger.api.info("rotateAsset(\(assetId)): \(vorher)° → 0°, Bearbeitungen entfernt")
            return AssetRotationResult(angle: 0, hasEdits: false)
        }

        // 2b. Die vollständige neue Liste setzen.
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["edits": neueListe])

        let (data, resp) = try await performData(for: request, retryClass: .onlyUnsent)
        let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? -1

        guard (200...299).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("rotateAsset failed (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
        AppLogger.api.info("rotateAsset(\(assetId)): \(vorher)° → \(nachher)°, \(neueListe.count) Bearbeitung(en)")
        return AssetRotationResult(angle: nachher, hasEdits: true)
    }
}
