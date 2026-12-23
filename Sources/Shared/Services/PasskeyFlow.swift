import Foundation
import Security

/// Fehler im Immich-v4.0.0-Passkey-Web-Login-Flow.
enum PasskeyError: LocalizedError, Equatable, Sendable {
    case noRandomness
    case httpsRequired
    case failed(String)
    case invalidCallback

    var errorDescription: String? {
        switch self {
        case .noRandomness:
            return String(localized: "Couldn't start passkey sign-in. Please try again.")
        case .httpsRequired:
            return String(localized: "Passkeys require an HTTPS server address.")
        case .failed(let message):
            return String(localized: "Passkey sign-in failed: \(message)")
        case .invalidCallback:
            return String(localized: "The server returned an invalid passkey callback.")
        }
    }
}

/// Ein PKCE-basierter Passkey-Anmeldeversuch gegen Immichs Web-Seite (`/auth/passkey#codeChallenge=…`).
///
/// Das Gegenstück auf dem Server (`web/src/routes/auth/passkey/+page.svelte`) meldet den Nutzer per
/// WebAuthn an, tauscht die Session gegen einen Einmalcode (`POST /api/auth/code`), beendet die
/// temporäre Browser-Session und leitet auf `app.immich:///passkey-callback?code=…` zurück.
/// Die App tauscht den Einmalcode mit `codeVerifier` via `POST /api/auth/exchange` gegen ein
/// Session-Access-Token — ganz ohne `AASA`/Associated-Domains auf dem Homeserver.
struct PasskeyAttempt: Sendable, Equatable {
    static let callbackScheme = OAuthAttempt.callbackScheme
    static let callbackPath = "passkey-callback"

    let codeVerifier: String

    var codeChallenge: String { OAuthAttempt.challenge(for: codeVerifier) }

    /// Erzeugt 32 Zufallsbytes als Base64URL (43 Zeichen — erfüllt `min(43).max(128)` von `AuthCodeExchangeDto`).
    init() throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PasskeyError.noRandomness
        }
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        self.init(codeVerifier: encoded)
    }

    init(codeVerifier: String) {
        self.codeVerifier = codeVerifier
    }

    /// Baut `<baseURL>/auth/passkey#codeChallenge=<challenge>`. Lehnt Klartext-HTTP ab.
    func authURL(baseURL: URL) throws -> URL {
        guard baseURL.scheme?.lowercased() == "https" else {
            throw PasskeyError.httpsRequired
        }
        var url = baseURL.appending(path: "auth/passkey")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PasskeyError.invalidCallback
        }
        components.fragment = "codeChallenge=\(codeChallenge)"
        url = components.url ?? url
        return url
    }

    /// Extrahiert den Einmalcode aus `app.immich:///passkey-callback?code=…`.
    /// Liefert `nil` bei Abbruch (leerer Callback ohne `code` und ohne `error`).
    func extractCode(from redirect: URL) throws -> String? {
        guard redirect.scheme?.lowercased() == Self.callbackScheme,
              redirect.path.contains(Self.callbackPath) else {
            throw PasskeyError.invalidCallback
        }
        let items = URLComponents(url: redirect, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let map = Dictionary(
            items.compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        if let error = map["error"], !error.isEmpty {
            throw PasskeyError.failed(error)
        }
        if let code = map["code"], !code.isEmpty {
            return code
        }
        return nil
    }
}

/// Netzwerkschritte für den Immich-v4.0.0-Passkey-App-Login (`GET /api/public/config`, `POST /api/auth/exchange`).
enum PasskeyFlow {

    /// Prüft, ob der Server Passkey-Login aktiviert hat und per HTTPS erreichbar ist.
    /// Auf Immich v3 (404 / fehlendes Feld) oder HTTP immer `false`.
    static func isEnabled(
        baseURL: URL,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async -> Bool {
        guard baseURL.scheme?.lowercased() == "https" else {
            return false
        }
        struct PublicConfig: Decodable {
            struct Passkey: Decodable {
                let enabled: Bool?
            }
            let passkey: Passkey?
        }

        let session = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let url = baseURL.appending(path: "api/public/config")
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let config = try? JSONDecoder().decode(PublicConfig.self, from: data) else {
            return false
        }
        return config.passkey?.enabled == true
    }

    /// Tauscht den Einmalcode vom Passkey-Web-Callback gegen ein Session-Access-Token (`POST /api/auth/exchange`).
    static func exchangeCode(
        baseURL: URL,
        code: String,
        codeVerifier: String,
        sessionConfiguration: URLSessionConfiguration = .default
    ) async throws -> LoginResponse {
        struct Body: Encodable {
            let code: String
            let codeVerifier: String
        }
        let endpoint = baseURL.appending(path: "api/auth/exchange")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(Body(code: code, codeVerifier: codeVerifier))

        let session = URLSession.mitSichererWeiterleitung(sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await ImmichAPIClient.performData(for: request, using: session, retryClass: .onlyUnsent)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 400, let detail = ImmichValidationError.parse(from: data) {
                AppLogger.api.error("exchangeAuthCode abgelehnt: \(detail, privacy: .public)")
            }
            throw APIError.httpError(http.statusCode)
        }
        return try JSONDecoder().decode(LoginResponse.self, from: data)
    }
}
