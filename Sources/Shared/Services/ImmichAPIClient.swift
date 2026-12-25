import Foundation

final class ImmichAPIClient: @unchecked Sendable {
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
    let downloadSession: URLSession
    /// Eigene Session für Datei-Uploads (`ImmichAPIClient+Upload`): längere Fristen
    /// für größere Videos über Mobilfunk/WLAN, inklusive TLS-Pinning und Weiterleitungsschutz.
    let uploadSession: URLSession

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

    func makeRequest(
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

        let uploadConfig = sessionConfiguration.copy() as! URLSessionConfiguration
        uploadConfig.timeoutIntervalForRequest = 120
        uploadConfig.timeoutIntervalForResource = 1800
        self.uploadSession = URLSession.mitSichererWeiterleitung(uploadConfig)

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

    /// Führt einen gestreamten Datei-Upload über `uploadSession` aus.
    func performUpload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, URLResponse) {
        try await uploadSession.upload(for: request, fromFile: fileURL)
    }

    /// Beendet alle internen `URLSession`s geordnet, sobald laufende Tasks abgeschlossen sind.
    func finishSessionsAndInvalidate() {
        session.finishTasksAndInvalidate()
        sessionAuthSession.finishTasksAndInvalidate()
        downloadSession.finishTasksAndInvalidate()
        uploadSession.finishTasksAndInvalidate()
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
    var assetBasePath: URL {
        routeLock.lock()
        defer { routeLock.unlock() }
        return _assetBasePath
    }

    func assetBase() -> (url: URL, string: String?) {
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

    static func isSimpleURLToken(_ s: String) -> Bool {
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
    let editedAssets: EditedAssetsStore

    // Pro-Zugriff erzeugte Coder: kein geteilter Zustand über parallele `async let`-Aufrufe.
    var jsonDecoder: JSONDecoder { JSONDecoder() }
    var jsonEncoder: JSONEncoder { JSONEncoder() }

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
