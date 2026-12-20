import Foundation

extension ImmichAPIClient {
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
            if http.statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("oauthAuthorize abgelehnt: \(detail, privacy: .public)")
            }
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
            if http.statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("oauthCallback abgelehnt: \(detail, privacy: .public)")
            }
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
            if http.statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("getSharedLinks abgelehnt: \(detail, privacy: .public)")
            }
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
            if http.statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("createSharedLink abgelehnt: \(detail, privacy: .public)")
            }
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
            if http.statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("addAssetsToSharedLink abgelehnt: \(detail, privacy: .public)")
            }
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
