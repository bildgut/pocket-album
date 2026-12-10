import CryptoKit
import Foundation
import Security

/// Ein OIDC/SSO-Anmeldeversuch mit PKCE (S256) über Immichs Mobile-Redirect-URI.
///
/// Immich fungiert dabei selbst als OAuth-Client; der Identity-Provider leitet auf
/// `app.immich:///oauth-callback` zurück, die von `ASWebAuthenticationSession` abgefangen wird.
struct OAuthAttempt: Sendable, Equatable {
    static let redirectURI = "app.immich:///oauth-callback"
    static let callbackScheme = "app.immich"

    let state: String
    let codeVerifier: String

    var codeChallenge: String { Self.challenge(for: codeVerifier) }

    /// Erzeugt frische Zufallswerte: 128-Bit-`state` und 256-Bit-`codeVerifier`.
    init() throws {
        try self.init(
            state: Self.randomText(byteCount: 16),
            codeVerifier: Self.randomText(byteCount: 32)
        )
    }

    init(state: String, codeVerifier: String) {
        self.state = state
        self.codeVerifier = codeVerifier
    }

    /// PKCE S256 Challenge für einen Verifier (RFC 7636 §4.2).
    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// Prüft, ob die Callback-URL zu diesem Versuch passt (`app.immich`, nicht-leerer `code`, passender `state`).
    func isRedirect(_ redirect: URL) -> Bool {
        guard redirect.scheme?.lowercased() == Self.callbackScheme else { return false }
        let items = Self.queryItems(redirect)
        guard let code = items["code"], !code.isEmpty else { return false }
        return items["state"] == state
    }

    /// Liefert die Ablehnungsmeldung des Providers (`error_description` oder `error`), sofern
    /// Schema und `state` zu diesem Versuch gehören.
    func refusal(in redirect: URL) -> String? {
        guard redirect.scheme?.lowercased() == Self.callbackScheme else { return nil }
        let items = Self.queryItems(redirect)
        guard let error = items["error"], !error.isEmpty, items["state"] == state else {
            return nil
        }
        if let description = items["error_description"], !description.isEmpty {
            return description
        }
        return error
    }

    /// Prüft eine vom Server gelieferte Identity-Provider-URL auf `http`/`https` mit Host.
    static func validatedProviderURL(_ rawURL: String) throws -> URL {
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty else {
            throw OAuthError.invalidProviderURL
        }
        return url
    }

    private static func queryItems(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(
            items.compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private static func randomText(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess else {
            throw OAuthError.noRandomness
        }
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Fehler im OIDC/OAuth-Anmeldeablauf.
enum OAuthError: LocalizedError, Equatable, Sendable {
    case noRandomness
    case invalidProviderURL
    case refused(String)
    case otherAttempt

    var errorDescription: String? {
        switch self {
        case .noRandomness:
            return String(localized: "Couldn't start single sign-on. Please try again.")
        case .invalidProviderURL:
            return String(localized: "The server sent a sign-in address that can't be opened.")
        case .refused(let message):
            return String(localized: "The sign-in provider refused: \(message)")
        case .otherAttempt:
            return String(localized: "That sign-in belongs to another attempt. Please sign in again.")
        }
    }
}

/// Server-Fähigkeiten rund um Passwort- und OIDC-Anmeldung (`/api/server/features` & `/api/server/config`).
struct ServerOAuthFeatures: Decodable, Equatable, Sendable {
    var passwordLogin: Bool
    var oauth: Bool
    var oauthAutoLaunch: Bool
    var oauthButtonText: String?

    init(
        passwordLogin: Bool = true,
        oauth: Bool = false,
        oauthAutoLaunch: Bool = false,
        oauthButtonText: String? = nil
    ) {
        self.passwordLogin = passwordLogin
        self.oauth = oauth
        self.oauthAutoLaunch = oauthAutoLaunch
        self.oauthButtonText = oauthButtonText
    }

    private enum CodingKeys: String, CodingKey {
        case passwordLogin, oauth, oauthAutoLaunch, oauthButtonText
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        passwordLogin = try c.decodeIfPresent(Bool.self, forKey: .passwordLogin) ?? true
        oauth = try c.decodeIfPresent(Bool.self, forKey: .oauth) ?? false
        oauthAutoLaunch = try c.decodeIfPresent(Bool.self, forKey: .oauthAutoLaunch) ?? false
        oauthButtonText = try c.decodeIfPresent(String.self, forKey: .oauthButtonText)
    }

    /// Beschriftung der SSO-Schaltfläche mit Fallback auf „Sign in with SSO“.
    var resolvedButtonText: String {
        let trimmed = oauthButtonText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? String(localized: "Sign in with SSO") : trimmed
    }
}

/// Netzwerkschritte für OIDC/PKCE gegen Immich — ohne AppKit/UIKit über ``URLSession/mitSichererWeiterleitung(_:)``.
enum OAuthFlow {

    /// Fragt `/api/server/features` (und bei aktivem OAuth optional `/api/server/config`) ab.
    static func fetchFeatures(
        baseURL: URL,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> ServerOAuthFeatures {
        let session = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }

        let featuresURL = baseURL.appending(path: "api/server/features")
        let (data, response) = try await session.data(from: featuresURL)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        var features = try JSONDecoder().decode(ServerOAuthFeatures.self, from: data)

        if features.oauth, features.oauthButtonText == nil {
            features.oauthButtonText = await fetchOptionalButtonText(baseURL: baseURL, session: session)
        }
        return features
    }

    /// Lädt die konfigurierte Beschriftung der SSO-Schaltfläche (`GET /api/server/config`).
    static func fetchButtonText(
        baseURL: URL,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async -> String {
        let session = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let raw = await fetchOptionalButtonText(baseURL: baseURL, session: session)
        return ServerOAuthFeatures(oauth: true, oauthButtonText: raw).resolvedButtonText
    }

    /// Startet den OAuth-Flow (`POST /api/oauth/authorize`) und liefert die geprüfte Provider-URL.
    static func authorize(
        baseURL: URL,
        attempt: OAuthAttempt,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> URL {
        struct Body: Encodable {
            let redirectUri: String
            let state: String
            let codeChallenge: String
        }
        struct Answer: Decodable {
            let url: String
        }

        let url = baseURL.appending(path: "api/oauth/authorize")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            Body(
                redirectUri: OAuthAttempt.redirectURI,
                state: attempt.state,
                codeChallenge: attempt.codeChallenge
            )
        )

        let session = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        return try OAuthAttempt.validatedProviderURL(answer.url)
    }

    /// Schließt den OAuth-Flow mit der Redirect-URL ab (`POST /api/oauth/callback`).
    static func callback(
        baseURL: URL,
        redirect: URL,
        attempt: OAuthAttempt,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> LoginResponse {
        if let refusal = attempt.refusal(in: redirect) {
            throw OAuthError.refused(refusal)
        }
        guard attempt.isRedirect(redirect) else {
            throw OAuthError.otherAttempt
        }

        struct Body: Encodable {
            let url: String
            let state: String
            let codeVerifier: String
        }

        let url = baseURL.appending(path: "api/oauth/callback")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            Body(
                url: redirect.absoluteString,
                state: attempt.state,
                codeVerifier: attempt.codeVerifier
            )
        )

        let session = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError.httpError(http.statusCode)
        }
        return try JSONDecoder().decode(LoginResponse.self, from: data)
    }

    private static func fetchOptionalButtonText(baseURL: URL, session: URLSession) async -> String? {
        struct Config: Decodable {
            let oauthButtonText: String?
        }
        let configURL = baseURL.appending(path: "api/server/config")
        guard let (data, response) = try? await session.data(from: configURL),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let config = try? JSONDecoder().decode(Config.self, from: data) else {
            return nil
        }
        return config.oauthButtonText
    }
}
