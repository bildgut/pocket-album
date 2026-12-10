import AVFoundation
import Foundation

final class ImmichAPIClient {
    private let routeLock = NSLock()
    private var _baseURL: URL
    private var _assetBasePath: URL
    private var _assetBaseString: String?
    private var _canonicalBaseURL: URL

    var baseURL: URL {
        routeLock.lock()
        defer { routeLock.unlock() }
        return _baseURL
    }

    var canonicalBaseURL: URL {
        routeLock.lock()
        defer { routeLock.unlock() }
        return _canonicalBaseURL
    }

    let apiKey: String
    let sessionToken: String?
    let sessionConfiguration: URLSessionConfiguration
    private let session: URLSession
    /// Session OHNE x-api-key Default-Header für Endpoints mit Session-Auth
    /// (z. B. ``unlockSession(password:sessionToken:)``) — Immich lehnt diese
    /// Calls mit 400 ab, wenn ein API-Key mitgesendet wird.
    private let sessionAuthSession: URLSession
    /// Eigene Session für Datei-Downloads (Offline-Lader): Auf langen, verlustreichen
    /// Strecken bleibt eine Datei auch mal länger als 30 s ohne Daten, ohne dass die
    /// Verbindung tot ist. Die normale `session` behält ihre kurze Frist.
    private let downloadSession: URLSession

    /// Frist ohne Daten für einen Datei-Download.
    static let downloadFrist: TimeInterval = 30

    /// Aktive Authentifizierungs-Kopfzeilen: API-Key hat Vorrang, sonst Bearer-Session-Token.
    var authHeaders: [String: String] {
        if !apiKey.isEmpty {
            return ["x-api-key": apiKey]
        }
        if let sessionToken, !sessionToken.isEmpty {
            return ["Authorization": "Bearer \(sessionToken)"]
        }
        return [:]
    }

    /// Schreibt die aktiven Auth-Header auf einen `URLRequest`.
    func applyAuthHeaders(to request: inout URLRequest) {
        for (header, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
    }

    private func makeRequest(
        url: URL,
        method: String = "GET",
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        contentType: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        request.httpMethod = method
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        applyAuthHeaders(to: &request)
        return request
    }

    /// - Parameter sessionConfiguration: Basis-Configuration für alle URLSessions
    ///   des Clients. Injizierbar für Tests (z. B. mit `protocolClasses`).
    init(
        baseURL: URL,
        canonicalBaseURL: URL? = nil,
        apiKey: String,
        sessionToken: String? = nil,
        sessionConfiguration: URLSessionConfiguration = .default,
        editedAssets: EditedAssetsStore = .shared,
        anfrageFrist: TimeInterval = 30
    ) {
        self._baseURL = baseURL
        self._canonicalBaseURL = canonicalBaseURL ?? baseURL
        self.apiKey = apiKey
        self.sessionToken = sessionToken
        self.sessionConfiguration = sessionConfiguration
        self.editedAssets = editedAssets
        let assetBase = baseURL.appending(path: "api/assets")
        self._assetBasePath = assetBase
        self._assetBaseString = Self.makeAssetBaseString(from: assetBase)

        // URLSession kopiert die Configuration beim Erzeugen — die Session ohne
        // Header zuerst anlegen, bevor die Kopie für die Auth-Session mutiert wird.
        self.sessionAuthSession = URLSession.mitSichererWeiterleitung(sessionConfiguration)

        // Download-Session: ohne Standard-Header (Auth hängt je Anfrage in
        // `downloadToFile`), nur die Frist ist länger.
        let downloadConfig = sessionConfiguration.copy() as! URLSessionConfiguration
        downloadConfig.timeoutIntervalForRequest = Self.downloadFrist
        self.downloadSession = URLSession.mitSichererWeiterleitung(downloadConfig)

        let config = sessionConfiguration.copy() as! URLSessionConfiguration
        var headers = (config.httpAdditionalHeaders as? [String: String]) ?? [:]
        headers["Accept"] = "application/json"
        headers.removeValue(forKey: "x-api-key")
        if !apiKey.isEmpty {
            headers["x-api-key"] = apiKey
        } else if let sessionToken, !sessionToken.isEmpty {
            headers["Authorization"] = "Bearer \(sessionToken)"
        }
        config.httpAdditionalHeaders = headers
        // Frist je Anfrage. Für Ping/Version/Schlüssel reicht ``kurzeFrist``: Bei
        // ausgeschaltetem VPN/Tailscale kommt kein Sofortfehler, sondern Schweigen —
        // sonst 30 s „Verbinde…“ trotz vorhandener Offline-Daten.
        config.timeoutIntervalForRequest = anfrageFrist
        // Keep-Alive gegen Immichs Node.js-Server: Node.js schließt untätige HTTP/1.1-
        // Sockets standardmäßig nach 5 s (`keepAliveTimeout`), während URLSession sie
        // länger im Verbindungspool hält. Wir deckeln `httpMaximumConnectionsPerHost`
        // auf 4 (statt System-Default 6), damit weniger ungenutzte Sockets im Pool
        // altern; verbleibende Keep-Alive-Abrisse (`.networkConnectionLost` / `ECONNRESET`)
        // fängt `performData` über `RequestRetryPolicy` ab.
        if config.httpMaximumConnectionsPerHost > 4 {
            config.httpMaximumConnectionsPerHost = 4
        }
        // HTTP/2 multiplexing: URLSession enables it automatically when the server
        // supports it. HTTP/1.1 pipelining (`httpShouldUsePipelining`) is ignored by
        // the modern loader, so it is no longer set.
        self.session = URLSession.mitSichererWeiterleitung(config)
    }

    /// Führt einen `URLRequest` mit zentraler Retry-Richtlinie (``RequestRetryPolicy``) aus.
    /// Prüft `Task.isCancelled` vor jedem Versuch sowie vor und nach jedem Backoff-Sleep.
    func performData(
        for request: URLRequest,
        using targetSession: URLSession? = nil,
        retryClass: RetryClass = .freely,
        maxAttempts: Int = 3
    ) async throws -> (Data, URLResponse) {
        try await Self.performData(
            for: request,
            using: targetSession ?? session,
            retryClass: retryClass,
            maxAttempts: maxAttempts
        )
    }

    static func performData(
        for request: URLRequest,
        using targetSession: URLSession,
        retryClass: RetryClass = .freely,
        maxAttempts: Int = 3,
        policy: RequestRetryPolicy? = nil
    ) async throws -> (Data, URLResponse) {
        let effectivePolicy = policy ?? RequestRetryPolicy(maxAttempts: maxAttempts)
        let attempts = effectivePolicy.maxAttempts

        for attempt in 0..<attempts {
            if Task.isCancelled {
                throw CancellationError()
            }
            do {
                let (data, response) = try await targetSession.data(for: request)
                if let http = response as? HTTPURLResponse,
                   let delay = effectivePolicy.retryDelay(
                       statusCode: http.statusCode,
                       retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"),
                       error: nil,
                       attempt: attempt,
                       retryClass: retryClass
                   ) {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    AppLogger.api.debug(
                        "Retry \(attempt + 1)/\(attempts - 1) für \(request.httpMethod ?? "GET") \(request.url?.path() ?? "") nach HTTP \(http.statusCode) in \(String(format: "%.2f", delay))s"
                    )
                    if delay > 0 {
                        try await Task.sleep(for: .seconds(delay))
                    }
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    continue
                }
                return (data, response)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw error is CancellationError ? error : CancellationError()
                }
                if let delay = effectivePolicy.retryDelay(
                    statusCode: nil,
                    retryAfterHeader: nil,
                    error: error,
                    attempt: attempt,
                    retryClass: retryClass
                ) {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    AppLogger.api.debug(
                        "Retry \(attempt + 1)/\(attempts - 1) für \(request.httpMethod ?? "GET") \(request.url?.path() ?? "") nach Fehler (\(error.localizedDescription)) in \(String(format: "%.2f", delay))s"
                    )
                    if delay > 0 {
                        try await Task.sleep(for: .seconds(delay))
                    }
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    continue
                }
                throw error
            }
        }
        throw CancellationError()
    }

    /// Beendet alle internen `URLSession`s geordnet, sobald laufende Tasks abgeschlossen sind.
    func finishSessionsAndInvalidate() {
        session.finishTasksAndInvalidate()
        sessionAuthSession.finishTasksAndInvalidate()
        downloadSession.finishTasksAndInvalidate()
    }

    /// `URLSession` hält sich selbst, bis sie invalidiert wird — ohne das blieben
    /// beide Sessions jedes freigegebenen Clients liegen (im iOS-Onboarding entsteht
    /// je Tastendruck einer). `finishTasks…` lässt laufende Anfragen zu Ende laufen.
    deinit {
        finishSessionsAndInvalidate()
    }

    /// Frist für die kurzen Erreichbarkeitsprüfungen (Ping, Version, Schlüssel).
    static let kurzeFrist: TimeInterval = 6

    // Cached base paths for URL construction (avoids per-call URLComponents parsing)
    private var assetBasePath: URL {
        routeLock.lock()
        defer { routeLock.unlock() }
        return _assetBasePath
    }

    private func assetBase() -> (url: URL, string: String?) {
        routeLock.lock()
        defer { routeLock.unlock() }
        return (_assetBasePath, _assetBaseString)
    }

    private static func makeAssetBaseString(from assetBaseURL: URL) -> String? {
        var s = assetBaseURL.absoluteString
        guard !s.contains("?"), !s.contains("#") else { return nil }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func isSimpleURLToken(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        for b in s.utf8 {
            let isDigit = (0x30...0x39).contains(b)
            let isUpper = (0x41...0x5A).contains(b)
            let isLower = (0x61...0x7A).contains(b)
            let isSafePunct = (b == 0x2D || b == 0x5F)
            if !(isDigit || isUpper || isLower || isSafePunct) {
                return false
            }
        }
        return true
    }

    /// Schaltet die aktive Server-Basis-URL im laufenden Betrieb um (z. B. zwischen
    /// Heimnetz-URL und externer URL), ohne dass bestehende Referenzen auf den
    /// `ImmichAPIClient` ungültig werden.
    func updateBaseURL(_ newURL: URL, canonicalURL: URL? = nil) {
        routeLock.lock()
        _baseURL = newURL
        let assetBase = newURL.appending(path: "api/assets")
        _assetBasePath = assetBase
        _assetBaseString = Self.makeAssetBaseString(from: assetBase)
        if let canonicalURL {
            _canonicalBaseURL = canonicalURL
        }
        routeLock.unlock()
    }

    /// Entscheidet je Asset, ob die Bild-URLs die bearbeitete Fassung anfordern.
    /// Siehe ``EditedAssetsStore`` — ohne `edited=true` liefert Immich dauerhaft das
    /// unbearbeitete Bild, auch Stunden nach einer Drehung.
    private let editedAssets: EditedAssetsStore

    // Pro-Zugriff erzeugte Coder: kein geteilter Zustand über parallele `async let`-Aufrufe.
    private var jsonDecoder: JSONDecoder { JSONDecoder() }
    private var jsonEncoder: JSONEncoder { JSONEncoder() }

    // MARK: - Server

    /// Authenticate with email/password to obtain a session token.
    /// Required for Sync Stream API endpoints (which reject API keys).
    static func login(
        baseURL: URL, email: String, password: String,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> LoginResponse {
        let url = baseURL.appending(path: "api/auth/login")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: String] = ["email": email, "password": password]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let einweg = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { einweg.finishTasksAndInvalidate() }
        let (data, response) = try await Self.performData(for: request, using: einweg, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }

        guard httpResponse.statusCode == 201 || httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 {
                throw APIError.loginFailed("Incorrect email or password")
            }
            throw APIError.httpError(httpResponse.statusCode)
        }

        return try JSONDecoder().decode(LoginResponse.self, from: data)
    }

    /// Prüft einen gespeicherten Session-Token via GET /api/users/me.
    ///
    /// Die Sync-Stream-Checkpoints hängen serverseitig an der Session — ein
    /// frischer Login bei jedem Verbinden würde sie verwerfen und einen
    /// kompletten Stream-Replay erzwingen. Deshalb: Token wiederverwenden,
    /// solange der Server ihn akzeptiert.
    ///
    /// - Returns: Die E-Mail des Kontos, dem der Token gehört (zum Abgleich
    ///   mit den gespeicherten Credentials), oder `nil` bei 401/403
    ///   (Token ungültig/abgelaufen → Neu-Login nötig).
    /// - Throws: Bei Netzwerk-/Serverfehlern (kein Urteil über den Token möglich).
    static func validateSessionToken(
        baseURL: URL, sessionToken: String,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> String? {
        let url = baseURL.appending(path: "api/users/me")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let einweg = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { einweg.finishTasksAndInvalidate() }
        let (data, response) = try await Self.performData(for: request, using: einweg, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            return nil
        }
        guard httpResponse.statusCode == 200 else {
            throw APIError.httpError(httpResponse.statusCode)
        }

        struct UserMeResponse: Decodable { let email: String }
        return try JSONDecoder().decode(UserMeResponse.self, from: data).email
    }

    /// Beendet eine Server-Session (POST /api/auth/logout) — Best Effort.
    /// Wird beim Neu-Login aufgerufen, damit sich verwaiste Sessions
    /// (samt ihrer Sync-Stream-Checkpoints) nicht auf dem Server ansammeln.
    static func logout(
        baseURL: URL, sessionToken: String,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async {
        let url = baseURL.appending(path: "api/auth/logout")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        do {
            let einweg = URLSession.mitSichererWeiterleitung(sessionConfiguration)
            defer { einweg.finishTasksAndInvalidate() }
            let (_, response) = try await einweg.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            AppLogger.api.debug("[logout] Alte Session beendet (status=\(status))")
        } catch {
            AppLogger.api.debug("[logout] Best-Effort-Logout fehlgeschlagen (ignoriert): \(error)")
        }
    }

    /// Unlock the "Locked Folder" for the current session.
    /// - Parameter sessionToken: Bearer token aus dem Login (wird für Session-Auth benötigt).
    ///   Wenn nil, fällt die Funktion auf den API-Key zurück.
    func unlockSession(password: String, sessionToken: String?) async throws -> Bool {
        let url = baseURL.appending(path: "api/auth/session/unlock")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        // KRITISCH: Dieser Endpoint braucht Session-Auth, KEIN API-Key.
        // Wir nutzen eine eigene URLSession OHNE den x-api-key Default-Header,
        // sonst lehnt Immich den Call mit 400 ab.
        if let token = sessionToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            AppLogger.api.info("[unlockSession] Using Bearer session token (length=\(token.count))")
        } else {
            AppLogger.api.error("[unlockSession] Kein sessionToken verfügbar – dieser Endpoint benötigt E-Mail/Passwort-Login")
            throw APIError.httpError(401)
        }

        let body: [String: String] = ["pinCode": password]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        AppLogger.api.debug("[unlockSession] Sending body with pinCode (length=\(password.count))")

        // Session ohne Default-Headers (kein x-api-key!) — aus der injizierten
        // Configuration erzeugt, damit Tests sie mocken können.
        let (data, response) = try await performData(for: request, using: sessionAuthSession, retryClass: .onlyUnsent)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }

        AppLogger.api.info("[unlockSession] status=\(httpResponse.statusCode), body=\(String(data: data, encoding: .utf8) ?? "<binary>")")

        guard httpResponse.statusCode == 200 || httpResponse.statusCode == 201 || httpResponse.statusCode == 204 else {
            if httpResponse.statusCode == 400 {
                // Immich returns 400 when the password is wrong
                return false
            }
            if httpResponse.statusCode == 401 {
                AppLogger.api.error("[unlockSession] 401 Unauthorized – sessionToken ungültig oder abgelaufen")
                throw APIError.httpError(401)
            }
            throw APIError.httpError(httpResponse.statusCode)
        }

        return true
    }

    /// Alle Assets des gesperrten Ordners (live, nicht gespeichert).
    /// Setzt eine entsperrte Sitzung voraus (``unlockSession(password:)``) — ohne sie
    /// lehnt der Server jede `visibility`-Bedingung ab, die `locked` treffen könnte.
    func fetchLockedAssets() async throws -> [Asset] {
        var filter = SearchFilter()
        filter.visibility = .equals(.locked)
        filter.trashedAt = .isNull
        return try await searchAllAssets(filter: filter)
    }

    func ping() async throws -> Bool {
        let url = baseURL.appending(path: "api/server/ping")
        let (data, response) = try await session.data(for: makeRequest(url: url))
        // 5xx: Der Proxy steht, Immich dahinter nicht — „nicht erreichbar“, nicht
        // „kein Immich“.
        if let status = (response as? HTTPURLResponse)?.statusCode, (500..<600).contains(status) {
            throw APIError.serverFehler(status)
        }
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            return false
        }
        let ping = try jsonDecoder.decode(ServerPing.self, from: data)
        return ping.res == "pong"
    }

    func getServerAbout() async throws -> ServerAbout {
        let url = baseURL.appending(path: "api/server/about")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode(ServerAbout.self, from: data)
    }

    func getServerVersion() async throws -> String {
        let url = baseURL.appending(path: "api/server/version")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        let sv = try jsonDecoder.decode(ServerVersion.self, from: data)
        return "\(sv.major).\(sv.minor).\(sv.patch)"
    }

    /// Prüft den API-Key mit einem Abruf, der ihn wirklich braucht.
    ///
    /// `ping` und `server/version` antworten auch ohne Schlüssel — ein vertippter
    /// oder zu schwach berechtigter Key sah danach "verbunden" aus, und alle Listen
    /// blieben leer. Abgefragt wird die Albumliste, weil `album.read` das eine Recht
    /// ist, ohne das keine Nutzung geht. Nur 401 und 403 zählen als Befund; andere
    /// Fehler sagen nichts über den Schlüssel und melden sich bei den eigentlichen
    /// Abrufen selbst.
    func pruefeSchluessel() async throws {
        let url = baseURL.appending(path: "api/albums")
        let (_, response) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        // Eine Weiterleitung auf denselben Host lässt ``SichereWeiterleitung`` zu —
        // landet sie auf einer Anmeldeseite, käme ein 200 mit HTML zurück.
        if let ziel = http.url, ziel.path != url.path { throw APIError.anmeldeseiteDazwischen }
        try Self.bewerteSchluesselAntwort(status: http.statusCode)
    }

    /// Nur 2xx heißt „gültig“. Eine Weiterleitung (Authelia, Cloudflare Access …)
    /// bricht ``SichereWeiterleitung`` ab — die 3xx kommt hier an und galt früher
    /// als Erfolg, ebenso ein 502 des Proxys.
    static func bewerteSchluesselAntwort(status: Int) throws {
        switch status {
        case 200..<300: return
        case 300..<400: throw APIError.anmeldeseiteDazwischen
        case 401: throw APIError.apiKeyRejected
        case 403: throw APIError.apiKeyLacksPermission("album.read")
        case 500..<600: throw APIError.serverFehler(status)
        default: throw APIError.httpError(status)
        }
    }

    /// Legt mit einer Session (nicht mit einem API-Key) einen neuen API-Key an
    /// (`POST /api/api-keys`) und gibt dessen `secret` zurück — der einzige
    /// Moment, in dem Immich den Schlüssel im Klartext herausgibt.
    static func erstelleApiKey(
        baseURL: URL, sessionToken: String, name: String, rechte: [String],
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> String {
        struct Koerper: Encodable { let name: String; let permissions: [String] }
        struct Antwort: Decodable { let secret: String }
        var request = URLRequest(url: baseURL.appending(path: "api/api-keys"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(Koerper(name: name, permissions: rechte))
        let sitzung = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { sitzung.finishTasksAndInvalidate() }
        let (data, response) = try await Self.performData(for: request, using: sitzung, retryClass: .onlyUnsent)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...201).contains(status) else { throw APIError.httpError(status) }
        return try JSONDecoder().decode(Antwort.self, from: data).secret
    }

    /// Ob der Server Anmeldung per Passwort erlaubt (`GET /api/server/features`,
    /// ohne Schlüssel erreichbar). `false` bei reinen SSO-Servern.
    func passwortLoginErlaubt() async throws -> Bool {
        struct Antwort: Decodable { let passwordLogin: Bool }
        let url = baseURL.appending(path: "api/server/features")
        let (data, _) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        return try jsonDecoder.decode(Antwort.self, from: data).passwordLogin
    }

    /// Die Rechte des eigenen API-Keys (`GET /api/api-keys/me`, verlangt selbst kein
    /// Recht). `["all"]` bei einem Vollzugriffs-Key.
    func eigeneKeyRechte() async throws -> Set<String> {
        struct Antwort: Decodable { let permissions: [String] }
        let url = baseURL.appending(path: "api/api-keys/me")
        let (data, response) = try await performData(for: makeRequest(url: url), retryClass: .freely)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return Set(try jsonDecoder.decode(Antwort.self, from: data).permissions)
    }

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

    // MARK: - Upload Checks

    /// Preflight check for duplicate files using their SHA-1 checksum.
    func checkBulkUpload(assets: [AssetBulkUploadCheckItem]) async throws -> [AssetBulkUploadCheckResult] {
        let url = baseURL.appending(path: "api/assets/bulk-upload-check")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        
        let body = ["assets": assets]
        request.httpBody = try jsonEncoder.encode(body)
        
        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        
        let decoded = try jsonDecoder.decode(AssetBulkUploadCheckResponse.self, from: data)
        return decoded.results
    }
    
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
            URLQueryItem(name: "shared", value: "true")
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

    // MARK: - Search

    /// CLIP-Suche mit serverseitigem Filter, eine Anfrage (ab Server v3.2.0).
    /// POST /api/search/smart   body: { "query": …, "filter": {…}, "size": … }
    ///
    /// Die strukturierte Form blättert nicht — `size` (höchstens 1000) ist zugleich
    /// der Deckel. CLIP kennt keine Trefferschwelle, die Wahl des Deckels steht deshalb
    /// in ``SearchQueryPlanner/resultCap(for:)``. Die Chips übersetzt
    /// ``ServerFilters/searchFilter``; beides lag früher hier, einmal doppelt.
    func smartSearch(query: String, filter: SearchFilter, size: Int) async throws -> [Asset] {
        struct Body: Encodable {
            let query: String
            let filter: SearchFilter
            let size: Int
        }
        let url = baseURL.appending(path: "api/search/smart")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        request.httpBody = try jsonEncoder.encode(Body(query: query, filter: filter, size: min(max(size, 1), 1000)))

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard statusCode == 200 else {
            if statusCode == 400 {
                AppLogger.api.error("smartSearch abgelehnt: \(String(decoding: data, as: UTF8.self), privacy: .public)")
            }
            throw APIError.httpError(statusCode)
        }
        let items = try jsonDecoder.decode(AssetSearchResponse.self, from: data).assets.items ?? []
        AppLogger.api.info("smartSearch '\(query)' + Filter: \(items.count) Treffer")
        return items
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
                AppLogger.api.error("searchAssets(query:) abgelehnt: \(String(decoding: data, as: UTF8.self), privacy: .public)")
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
    /// (`shared=false` liefert nur Alben, die dem Konto gehören, `album.read` hat
    /// jeder Schlüssel dieser App) — deren `owner.id` ist das Konto. Wer weder das
    /// eine darf noch ein eigenes Album hat, bekommt `nil`: lieber keine Aussage als
    /// eine geratene, an der ein Löschen hängt.
    func kontoKennung() async -> String? {
        if let id = try? await getMyUserId() { return id }
        var components = URLComponents(url: baseURL.appending(path: "api/albums"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "shared", value: "false")]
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
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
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
            body["description"] = description
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (_, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        AppLogger.api.info("updateAlbum(\(id)): name='\(name)' description='\(description ?? "")'")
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

    // MARK: - OAuth / OIDC

    /// Fragt die OAuth-/Login-Konfiguration des Servers ab (`GET /api/server/features` + Button-Text-Fallback).
    func getOAuthConfig() async throws -> ServerOAuthFeatures {
        try await Self.getOAuthConfig(baseURL: baseURL, sessionConfiguration: sessionConfiguration)
    }

    /// Pre-Login-Abfrage der OAuth-Konfiguration gegen eine beliebige Server-URL über `URLSession.mitSichererWeiterleitung`.
    static func getOAuthConfig(
        baseURL: URL,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> ServerOAuthFeatures {
        try await OAuthFlow.fetchFeatures(baseURL: baseURL, sessionConfiguration: sessionConfiguration)
    }

    /// Startet den OAuth-Flow (`POST /api/oauth/authorize`) und liefert die geprüfte Provider-URL.
    func oauthAuthorize(redirectUri: String, state: String, codeChallenge: String) async throws -> URL {
        try await Self.oauthAuthorize(
            baseURL: baseURL,
            redirectUri: redirectUri,
            state: state,
            codeChallenge: codeChallenge,
            sessionConfiguration: sessionConfiguration
        )
    }

    /// Startet den OAuth-Flow anhand eines ``OAuthAttempt``.
    func oauthAuthorize(_ attempt: OAuthAttempt) async throws -> URL {
        try await OAuthFlow.authorize(
            baseURL: baseURL,
            attempt: attempt,
            sessionConfiguration: sessionConfiguration
        )
    }

    /// Pre-Login-Start des OAuth-Flows gegen eine beliebige Server-URL über `URLSession.mitSichererWeiterleitung`.
    static func oauthAuthorize(
        baseURL: URL,
        redirectUri: String,
        state: String,
        codeChallenge: String,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> URL {
        struct AuthorizeBody: Encodable {
            let redirectUri: String
            let state: String
            let codeChallenge: String
        }
        struct AuthorizeResponse: Decodable {
            let url: String
        }

        let endpoint = baseURL.appending(path: "api/oauth/authorize")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            AuthorizeBody(redirectUri: redirectUri, state: state, codeChallenge: codeChallenge)
        )

        let einweg = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { einweg.finishTasksAndInvalidate() }
        let (data, response) = try await Self.performData(for: request, using: einweg, retryClass: .freely)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        let decoded = try JSONDecoder().decode(AuthorizeResponse.self, from: data)
        return try OAuthAttempt.validatedProviderURL(decoded.url)
    }

    /// Tauscht die OAuth-Callback-URL (`POST /api/oauth/callback`) gegen ein Session-Access-Token.
    func oauthCallback(url: String, state: String, codeVerifier: String) async throws -> String {
        try await Self.oauthCallback(
            baseURL: baseURL,
            url: url,
            state: state,
            codeVerifier: codeVerifier,
            sessionConfiguration: sessionConfiguration
        )
    }

    /// Schließt einen ``OAuthAttempt`` mit geprüfter Redirect-URL ab und liefert das Session-Access-Token.
    func oauthCallback(redirect: URL, attempt: OAuthAttempt) async throws -> String {
        try await OAuthFlow.callback(
            baseURL: baseURL,
            redirect: redirect,
            attempt: attempt,
            sessionConfiguration: sessionConfiguration
        ).accessToken
    }

    /// Pre-Login-Callback gegen eine beliebige Server-URL über `URLSession.mitSichererWeiterleitung`.
    static func oauthCallback(
        baseURL: URL,
        url: String,
        state: String,
        codeVerifier: String,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> String {
        struct CallbackBody: Encodable {
            let url: String
            let state: String
            let codeVerifier: String
        }

        let endpoint = baseURL.appending(path: "api/oauth/callback")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            CallbackBody(url: url, state: state, codeVerifier: codeVerifier)
        )

        let einweg = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { einweg.finishTasksAndInvalidate() }
        let (data, response) = try await Self.performData(for: request, using: einweg, retryClass: .onlyUnsent)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        return try JSONDecoder().decode(LoginResponse.self, from: data).accessToken
    }

    // MARK: - Shared Links

    /// Lädt alle vom aktuellen Benutzer angelegten Shared Links (`GET /api/shared-links`).
    func getSharedLinks() async throws -> [SharedLinkInfo] {
        let url = baseURL.appending(path: "api/shared-links")
        let request = makeRequest(url: url)
        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        return try jsonDecoder.decode([SharedLinkInfo].self, from: data)
    }

    /// Erzeugt einen neuen Shared Link für ausgewählte Assets (`POST /api/shared-links`).
    func createSharedLink(
        assetIds: [String],
        description: String? = nil,
        showMetadata: Bool = true,
        allowDownload: Bool = true
    ) async throws -> SharedLinkInfo {
        struct Body: Encodable {
            let type: String
            let assetIds: [String]
            let description: String?
            let showMetadata: Bool
            let allowDownload: Bool
        }
        let url = baseURL.appending(path: "api/shared-links")
        var request = makeRequest(url: url, method: "POST", contentType: "application/json")
        request.httpBody = try jsonEncoder.encode(
            Body(
                type: "INDIVIDUAL",
                assetIds: assetIds,
                description: description,
                showMetadata: showMetadata,
                allowDownload: allowDownload
            )
        )
        let (data, response) = try await performData(for: request, retryClass: .onlyUnsent)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        return try jsonDecoder.decode(SharedLinkInfo.self, from: data)
    }

    /// Fügt weitere Assets zu einem bestehenden Shared Link hinzu (`PUT /api/shared-links/{id}/assets`).
    func addAssetsToSharedLink(linkId: String, assetIds: [String]) async throws {
        struct Body: Encodable {
            let assetIds: [String]
        }
        struct ItemResult: Decodable {
            let assetId: String
            let success: Bool
            let error: String?
        }

        let url = baseURL.appending(path: "api/shared-links/\(linkId)/assets")
        var request = makeRequest(url: url, method: "PUT", contentType: "application/json")
        request.httpBody = try jsonEncoder.encode(Body(assetIds: assetIds))

        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        if !data.isEmpty, let results = try? jsonDecoder.decode([ItemResult].self, from: data) {
            let failures = results.filter { !$0.success && $0.error != "duplicate" }
            if !failures.isEmpty {
                throw APIError.operationFailed("\(failures.count) assets could not be added to the shared link.")
            }
        }
    }
}

// MARK: - Data Models: Shared Links

struct SharedLinkInfo: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let key: String
    let type: String
    var description: String?
    var slug: String?
    var createdAt: String?
    var expiresAt: String?
    var allowDownload: Bool?
    var allowUpload: Bool?
    var showMetadata: Bool?
    var password: String?
    var userId: String?
    var assets: [Asset]
    var album: Album?

    init(
        id: String,
        key: String,
        type: String,
        description: String? = nil,
        slug: String? = nil,
        createdAt: String? = nil,
        expiresAt: String? = nil,
        allowDownload: Bool? = nil,
        allowUpload: Bool? = nil,
        showMetadata: Bool? = nil,
        password: String? = nil,
        userId: String? = nil,
        assets: [Asset] = [],
        album: Album? = nil
    ) {
        self.id = id
        self.key = key
        self.type = type
        self.description = description
        self.slug = slug
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.allowDownload = allowDownload
        self.allowUpload = allowUpload
        self.showMetadata = showMetadata
        self.password = password
        self.userId = userId
        self.assets = assets
        self.album = album
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        key = try container.decode(String.self, forKey: .key)
        type = try container.decode(String.self, forKey: .type)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        slug = try container.decodeIfPresent(String.self, forKey: .slug)
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
        allowDownload = try container.decodeIfPresent(Bool.self, forKey: .allowDownload)
        allowUpload = try container.decodeIfPresent(Bool.self, forKey: .allowUpload)
        showMetadata = try container.decodeIfPresent(Bool.self, forKey: .showMetadata)
        password = try container.decodeIfPresent(String.self, forKey: .password)
        userId = try container.decodeIfPresent(String.self, forKey: .userId)
        assets = try container.decodeIfPresent([Asset].self, forKey: .assets) ?? []
        album = try container.decodeIfPresent(Album.self, forKey: .album)
    }

    private enum CodingKeys: String, CodingKey {
        case id, key, type, description, slug, createdAt, expiresAt
        case allowDownload, allowUpload, showMetadata, password, userId, assets, album
    }
}

// MARK: - Data Models: Dedup
struct AssetBulkUploadCheckItem: Codable {
    let id: String
    let checksum: String // SHA-1 hex
}

struct AssetBulkUploadCheckResult: Codable {
    let id: String
    let action: String   // "accept" or "reject"
    let assetId: String? // the asset ID on the server if rejected/duplicate
    let isTrashed: Bool?
    let reason: String?
}

struct AssetBulkUploadCheckResponse: Codable {
    let results: [AssetBulkUploadCheckResult]
}

// MARK: - Errors

enum APIError: LocalizedError, Equatable {
    case httpError(Int)
    case invalidResponse
    case loginFailed(String)
    case operationFailed(String)
    /// Der Server kennt den API-Key nicht (401).
    case apiKeyRejected
    /// Der Key ist gültig, aber ihm fehlt die genannte Berechtigung (403).
    case apiKeyLacksPermission(String)
    /// Ein Proxy leitet auf eine Anmeldeseite um (3xx) — nicht unterstützt.
    case anmeldeseiteDazwischen
    /// Der Server antwortet mit 5xx.
    case serverFehler(Int)
    /// Es antwortet etwas, aber kein Immich (z. B. HTML mit Status 200).
    case keinImmich

    var errorDescription: String? {
        switch self {
        case .httpError(let code): return "Server returned HTTP \(code)"
        case .invalidResponse: return "Invalid response from server"
        case .loginFailed(let msg): return msg
        case .operationFailed(let msg): return msg
        case .apiKeyRejected: return "The server doesn't accept this API key."
        case .apiKeyLacksPermission(let recht): return "This API key is missing the permission \(recht)."
        case .anmeldeseiteDazwischen:
            return "The server redirects to a login page — proxy logins are not supported."
        case .serverFehler(let code): return "The server responded with an error (HTTP \(code))."
        case .keinImmich: return "This is not an Immich server."
        }
    }

    /// Ein Befund über den Schlüssel selbst — dann hilft kein Offline-Modus,
    /// der Nutzer muss den Key ändern.
    var betrifftSchluessel: Bool {
        switch self {
        case .apiKeyRejected, .apiKeyLacksPermission: true
        default: false
        }
    }
}

/// Response from POST /api/auth/login
struct LoginResponse: Decodable {
    let accessToken: String
    let userId: String?
    let userEmail: String?
    let name: String?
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
