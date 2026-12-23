import Foundation
import Observation

/// Zustand und Logik des Onboardings — ohne SwiftUI, damit alles ohne Oberfläche
/// prüfbar ist. Die Ansichten unter `Onboarding/` lesen nur und rufen Methoden.
///
/// Zugangsdaten verlassen dieses Modell erst in ``verbinde(mit:)``: Bis dahin prüft
/// es mit eigenen, kurzlebigen `ImmichAPIClient`s.
@Observable
@MainActor
final class PhoneEinrichtung {

    enum Schritt: Equatable { case vorspann, server, key, anmelden, fertig }

    enum ServerStand: Equatable {
        case leer, prueft
        case gefunden(URL, ImmichVersion)
        case zuAlt(ImmichVersion)
        case keinImmich, nichtErreichbar
    }

    var schritt: Schritt
    private(set) var server: ServerStand = .leer
    /// `false` bei reinen SSO-Servern — dann gibt es keinen Anmeldelink.
    private(set) var passwortLoginErlaubt = true
    /// Vom Server gemeldete OAuth-/OIDC-Konfiguration (`/api/server/features` + `/api/server/config`).
    private(set) var oauthFeatures: ServerOAuthFeatures?
    /// `true`, wenn der Server Passkeys aktiviert hat und per HTTPS erreichbar ist (Immich v4.0.0+).
    private(set) var passkeyVerfuegbar = false
    /// Vom System abgelehntes Server-Zertifikat bei der Server- oder OAuth-Prüfung.
    var abgelehntesZertifikat: ServerTrust.Refused?

    var oauthVerfuegbar: Bool {
        oauthFeatures?.oauth == true
    }

    var oauthButtonText: String {
        let raw = oauthFeatures?.oauthButtonText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "Mit SSO / Passkey anmelden" : raw
    }

    let konfiguration: URLSessionConfiguration
    private let verzoegerung: Duration
    private var serverLauf = 0
    private var serverAufgabe: Task<Void, Never>?

    init(mitVorspann: Bool,
         konfiguration: URLSessionConfiguration = .default,
         verzoegerung: Duration = .milliseconds(600)) {
        self.schritt = mitVorspann ? .vorspann : .server
        self.konfiguration = konfiguration
        self.verzoegerung = verzoegerung
    }

    var serverURL: URL? {
        if case .gefunden(let url, _) = server { return url }
        return nil
    }

    /// Beim Tippen: wartet `verzoegerung` ab, ein neuer Tastendruck bricht ab.
    func serverEingabeGeaendert(_ text: String) {
        serverAufgabe?.cancel()
        // Sofort, nicht erst nach der Wartezeit: Sonst bliebe „Weiter“ mit der
        // alten Adresse aktiv. Die Laufnummer entwertet zugleich einen laufenden
        // älteren Lauf.
        serverLauf += 1
        server = ServerAdresse.kandidaten(fuer: text).isEmpty ? .leer : .prueft
        abgelehntesZertifikat = nil
        oauthFeatures = nil
        vergissKey()
        serverAufgabe = Task { [verzoegerung] in
            try? await Task.sleep(for: verzoegerung)
            guard !Task.isCancelled else { return }
            await self.pruefeServer(text)
        }
    }

    /// Aus „Einfügen“: sofort prüfen. Die Wartezeit ist nur fürs Tippen da, wo
    /// jede Taste eine halbe Adresse ergibt.
    func serverEingefuegt(_ text: String) {
        serverEingabeGeaendert(text)
        serverAufgabe?.cancel()
        serverAufgabe = Task { await self.pruefeServer(text) }
    }

    /// Versucht die Kandidaten der Reihe nach. Nur der **jüngste** Lauf schreibt
    /// sein Ergebnis — ein langsamer alter darf ein neueres nicht überschreiben.
    func pruefeServer(_ text: String) async {
        serverLauf += 1
        let lauf = serverLauf
        let kandidaten = ServerAdresse.kandidaten(fuer: text)
        guard !kandidaten.isEmpty else {
            server = .leer
            oauthFeatures = nil
            passkeyVerfuegbar = false
            abgelehntesZertifikat = nil
            return
        }
        server = .prueft
        abgelehntesZertifikat = nil

        // https und http **gleichzeitig**, jeweils mit kurzer Frist: Nacheinander mit
        // 30 s je Versuch stand ein Server hinter ausgeschaltetem VPN bis zu einer
        // Minute auf „prüft“. Gewählt wird trotzdem in der Reihenfolge der Kandidaten.
        // Nur gelesen (URLSession kopiert sie), daher unbedenklich über die Grenze.
        let konfiguration = self.konfiguration
        let einzeln = await withTaskGroup(of: (Int, ServerStand, ServerOAuthFeatures, Bool, ServerTrust.Refused?).self) { gruppe in
            for (i, url) in kandidaten.enumerated() {
                gruppe.addTask {
                    let result = await Self.pruefeMitOAuth(url: url, konfiguration: konfiguration)
                    return (i, result.stand, result.features, result.passkeyEnabled, result.refused)
                }
            }
            var alle: [(Int, ServerStand, ServerOAuthFeatures, Bool, ServerTrust.Refused?)] = []
            for await e in gruppe { alle.append(e) }
            return alle.sorted { $0.0 < $1.0 }
        }
        let gewinner = Self.waehleMitOAuth(einzeln.map { ($0.1, $0.2, $0.3, $0.4) })
        guard lauf == serverLauf else { return }
        server = gewinner.stand
        passwortLoginErlaubt = gewinner.features.passwordLogin
        if case .gefunden = gewinner.stand {
            oauthFeatures = gewinner.features
            passkeyVerfuegbar = gewinner.passkeyEnabled
            abgelehntesZertifikat = nil
        } else {
            oauthFeatures = nil
            passkeyVerfuegbar = false
            abgelehntesZertifikat = gewinner.refused
        }
    }

    /// Der erste Kandidat mit Befund (gefunden/zu alt) gewinnt; sonst „kein Immich“,
    /// wenn irgendwo etwas Fremdes antwortete, sonst „nicht erreichbar“.
    nonisolated static func waehle(_ einzeln: [(ServerStand, Bool)]) -> (ServerStand, Bool) {
        for (stand, login) in einzeln {
            switch stand {
            case .gefunden, .zuAlt: return (stand, login)
            default: continue
            }
        }
        if einzeln.contains(where: { $0.0 == .keinImmich }) { return (.keinImmich, true) }
        return (.nichtErreichbar, true)
    }

    private nonisolated static func waehleMitOAuth(
        _ einzeln: [(ServerStand, ServerOAuthFeatures, Bool, ServerTrust.Refused?)]
    ) -> (stand: ServerStand, features: ServerOAuthFeatures, passkeyEnabled: Bool, refused: ServerTrust.Refused?) {
        for (stand, features, passkeyEnabled, _) in einzeln {
            switch stand {
            case .gefunden, .zuAlt: return (stand, features, passkeyEnabled, nil)
            default: continue
            }
        }
        if let refused = einzeln.compactMap(\.3).first {
            return (.nichtErreichbar, ServerOAuthFeatures(), false, refused)
        }
        if einzeln.contains(where: { $0.0 == .keinImmich }) {
            return (.keinImmich, ServerOAuthFeatures(), false, nil)
        }
        return (.nichtErreichbar, ServerOAuthFeatures(), false, nil)
    }

    /// Eine Adresse. 5xx (Proxy ohne laufenden Immich dahinter) ist „nicht
    /// erreichbar“, nicht „kein Immich“.
    nonisolated private static func pruefeMitOAuth(
        url: URL,
        konfiguration: URLSessionConfiguration
    ) async -> (stand: ServerStand, features: ServerOAuthFeatures, passkeyEnabled: Bool, refused: ServerTrust.Refused?) {
        let client = ImmichAPIClient(baseURL: url, apiKey: "", sessionConfiguration: konfiguration,
                                     anfrageFrist: ImmichAPIClient.kurzeFrist)
        do {
            guard try await client.ping(),
                  let version = ImmichVersion(try await client.getServerVersion())
            else { return (.keinImmich, ServerOAuthFeatures(), false, nil) }
            if version < .mindestens { return (.zuAlt(version), ServerOAuthFeatures(), false, nil) }
            let features = (try? await client.getOAuthConfig()) ?? ServerOAuthFeatures()
            let passkeyEnabled = version.major >= 4
                ? await PasskeyFlow.isEnabled(baseURL: url, sessionConfiguration: konfiguration)
                : false
            return (.gefunden(url, version), features, passkeyEnabled, nil)
        } catch is DecodingError {
            return (.keinImmich, ServerOAuthFeatures(), false, nil)
        } catch {
            return (.nichtErreichbar, ServerOAuthFeatures(), false, ServerTrust.refused(in: error))
        }
    }

    // MARK: - Key

    enum KeyStand: Equatable {
        case leer, prueft
        case gueltig(KeyRechte)
        case abgelehnt, ohneAlbumRecht
        case fehler(String)
    }

    /// Was der Key darf, den das Hilfe-Blatt empfiehlt bzw. die Anmeldung anlegt.
    enum Umfang: CaseIterable {
        case nurAnsehen, voll
        var rechte: [String] {
            let lesen = ["album.read", "asset.read", "asset.view", "asset.download", "asset.statistics", "person.read", "user.read"]
            return self == .voll ? lesen + [KeyRechte.favorit, KeyRechte.loeschen] : lesen
        }
    }

    private(set) var key: KeyStand = .leer
    var umfang: Umfang = .voll
    /// Der zuletzt **erfolgreich** geprüfte Key, getrimmt.
    private(set) var gepruefterKey = ""
    /// Aus OAuth/Passkey gewonnenes Session-Access-Token (alternativ zum API-Key).
    private(set) var oauthSessionToken: String?
    private var keyLauf = 0

    /// Ein Key gehört zu genau einem Server: Ändert sich die Adresse, gilt er nicht mehr.
    private func vergissKey() {
        keyLauf += 1
        key = .leer
        gepruefterKey = ""
        oauthSessionToken = nil
    }

    var kannVerbinden: Bool {
        guard serverURL != nil else { return false }
        if case .gueltig = key { return true }
        return !(oauthSessionToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Wie bei der Server-Prüfung schreibt nur der **jüngste** Lauf: Das Feld
    /// ändert sich bei jedem Tastendruck, und ein langsamer alter Lauf dürfte sonst
    /// einen anderen Key speichern als den, der im Feld steht.
    func pruefeKey(_ text: String) async {
        keyLauf += 1
        let lauf = keyLauf
        let eingabe = text.trimmingCharacters(in: .whitespacesAndNewlines)
        gepruefterKey = ""
        oauthSessionToken = nil
        guard let url = serverURL, !eingabe.isEmpty else { key = .leer; return }
        key = .prueft
        let client = ImmichAPIClient(baseURL: url, apiKey: eingabe, sessionConfiguration: konfiguration)
        let ergebnis: KeyStand
        do {
            try await client.pruefeSchluessel()
            var rechte = KeyRechte()
            if let gemeldet = try? await client.eigeneKeyRechte() { rechte.uebernimmMeldung(gemeldet) }
            ergebnis = .gueltig(rechte)
        } catch APIError.apiKeyRejected {
            ergebnis = .abgelehnt
        } catch APIError.apiKeyLacksPermission {
            ergebnis = .ohneAlbumRecht
        } catch APIError.anmeldeseiteDazwischen {
            ergebnis = .fehler(OnboardingTexts.keyProxyAnmeldung)
        } catch APIError.serverFehler {
            ergebnis = .fehler(OnboardingTexts.keyServerFehler)
        } catch {
            abgelehntesZertifikat = ServerTrust.refused(in: error)
            ergebnis = .fehler(error.localizedDescription)
        }
        guard lauf == keyLauf else { return }
        key = ergebnis
        if case .gueltig = ergebnis { gepruefterKey = eingabe }
    }

    // MARK: - Anmelden

    private(set) var anmeldungLaeuft = false
    private(set) var anmeldeFehler: String?

    /// Meldet sich einmal an, legt einen Key mit ``umfang`` an, meldet sich wieder ab
    /// und prüft den neuen Key wie einen eingefügten. Das Passwort ist nur Parameter:
    /// Es wird nirgends gespeichert und geht nur an `POST /api/auth/login`.
    func meldeAn(email: String, passwort: String, geraet: String) async {
        guard let url = serverURL, !anmeldungLaeuft else { return }
        anmeldungLaeuft = true
        anmeldeFehler = nil
        abgelehntesZertifikat = nil
        defer { anmeldungLaeuft = false }

        let token: String
        do {
            token = try await ImmichAPIClient.login(
                baseURL: url, email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                password: passwort, sessionConfiguration: konfiguration
            ).accessToken
        } catch APIError.loginFailed {
            anmeldeFehler = OnboardingTexts.falschesPasswort
            return
        } catch {
            abgelehntesZertifikat = ServerTrust.refused(in: error)
            anmeldeFehler = error.localizedDescription
            return
        }

        let neuerKey: String
        do {
            neuerKey = try await ImmichAPIClient.erstelleApiKey(
                baseURL: url, sessionToken: token, name: "Pocket Album (\(geraet))",
                rechte: umfang.rechte, sessionConfiguration: konfiguration
            )
        } catch {
            await ImmichAPIClient.logout(baseURL: url, sessionToken: token, sessionConfiguration: konfiguration)
            abgelehntesZertifikat = ServerTrust.refused(in: error)
            anmeldeFehler = OnboardingTexts.keyAnlageGescheitert(error.localizedDescription)
            return
        }
        await ImmichAPIClient.logout(baseURL: url, sessionToken: token, sessionConfiguration: konfiguration)
        await pruefeKey(neuerKey)
        if kannVerbinden { schritt = .key }
    }

    /// Startet den OIDC-/Passkey-Flow (`POST /api/oauth/authorize`).
    func starteOAuthAutorisierung() async throws -> (attempt: OAuthAttempt, authURL: URL) {
        guard let url = serverURL else {
            throw APIError.invalidResponse
        }
        anmeldeFehler = nil
        abgelehntesZertifikat = nil
        let attempt = try OAuthAttempt()
        let client = ImmichAPIClient(baseURL: url, apiKey: "", sessionConfiguration: konfiguration)
        do {
            let authURL = try await client.oauthAuthorize(
                redirectUri: OAuthAttempt.redirectURI,
                state: attempt.state,
                codeChallenge: attempt.codeChallenge
            )
            return (attempt, authURL)
        } catch {
            setzeOAuthFehler(error)
            throw error
        }
    }

    /// Verifiziert die OAuth-Callback-URL (`POST /api/oauth/callback`), speichert das
    /// Session-Token im Onboarding-Zustand und wechselt direkt zur Zusammenfassung.
    func schliesseOAuthAb(callbackURL: URL, attempt: OAuthAttempt) async -> Bool {
        guard let url = serverURL else { return false }
        anmeldeFehler = nil
        abgelehntesZertifikat = nil
        do {
            if let refusedMessage = attempt.refusal(in: callbackURL) {
                throw OAuthError.refused(refusedMessage)
            }
            guard attempt.isRedirect(callbackURL) else {
                throw OAuthError.otherAttempt
            }
            let client = ImmichAPIClient(baseURL: url, apiKey: "", sessionConfiguration: konfiguration)
            let token = try await client.oauthCallback(
                url: callbackURL.absoluteString,
                state: attempt.state,
                codeVerifier: attempt.codeVerifier
            )
            gepruefterKey = ""
            key = .leer
            oauthSessionToken = token
            await weiterZuFertig()
            return true
        } catch {
            setzeOAuthFehler(error)
            return false
        }
    }

    /// Startet den Immich-v4.0.0-Passkey-Web-Login (`/auth/passkey#codeChallenge=…`).
    func startePasskeyAutorisierung() throws -> (attempt: PasskeyAttempt, authURL: URL) {
        guard let url = serverURL else {
            throw APIError.invalidResponse
        }
        anmeldeFehler = nil
        abgelehntesZertifikat = nil
        let attempt = try PasskeyAttempt()
        let authURL = try attempt.authURL(baseURL: url)
        return (attempt, authURL)
    }

    /// Tauscht den Einmalcode aus dem Passkey-Callback gegen ein Session-Access-Token (`POST /api/auth/exchange`).
    func schliessePasskeyAb(callbackURL: URL, attempt: PasskeyAttempt) async -> Bool {
        guard let url = serverURL else { return false }
        anmeldeFehler = nil
        abgelehntesZertifikat = nil
        do {
            guard let code = try attempt.extractCode(from: callbackURL) else {
                return false
            }
            let login = try await PasskeyFlow.exchangeCode(
                baseURL: url,
                code: code,
                codeVerifier: attempt.codeVerifier,
                sessionConfiguration: konfiguration
            )
            gepruefterKey = ""
            key = .leer
            oauthSessionToken = login.accessToken
            await weiterZuFertig()
            return true
        } catch {
            setzeOAuthFehler(error)
            return false
        }
    }

    func setzeOAuthFehler(_ fehler: Error) {
        if let refused = ServerTrust.refused(in: fehler) {
            abgelehntesZertifikat = refused
        } else {
            anmeldeFehler = (fehler as? LocalizedError)?.errorDescription ?? fehler.localizedDescription
        }
    }

    // MARK: - Fertig

    struct Zusammenfassung: Equatable {
        /// `nil`, wenn die Albumliste scheiterte — dann keine erfundene „0 Alben“.
        let alben: Int?
        /// `nil`, wenn der Key `asset.statistics` nicht hat — dann entfällt die Zahl.
        let fotos: Int?
        /// Rohdaten der Titelbilder; Nukes Pipeline hat vor dem Verbinden noch keinen Key.
        let titelbilder: [Data]
    }

    private(set) var zusammenfassung: Zusammenfassung?

    func weiterZuFertig() async {
        guard kannVerbinden, let url = serverURL else { return }
        schritt = .fertig
        let client = ImmichAPIClient(
            baseURL: url,
            apiKey: gepruefterKey,
            sessionToken: oauthSessionToken,
            sessionConfiguration: konfiguration
        )
        let alben = try? await client.getAlbums()
        let fotos = try? await client.searchStatistics(filter: .visibleLibrary(type: nil))
        var bilder: [Data] = []
        let session = URLSession.mitSichererWeiterleitung(konfiguration)
        defer { session.finishTasksAndInvalidate() }
        for id in (alben ?? []).compactMap(\.albumThumbnailAssetId).prefix(6) {
            var request = URLRequest(url: client.thumbnailURL(assetId: id, size: .thumbnail, edited: false))
            client.applyAuthHeaders(to: &request)
            if let (data, _) = try? await session.data(for: request) { bilder.append(data) }
        }
        zusammenfassung = Zusammenfassung(alben: alben?.count, fotos: fotos, titelbilder: bilder)
    }

    /// Meldung, wenn `connect` am Ende doch scheitert — der Fertig-Bildschirm zeigt
    /// sie und gibt den Knopf wieder frei.
    private(set) var verbindeFehler: String?

    /// Erst hier gehen die Zugangsdaten an den `ConnectionManager` (Keychain).
    func verbinde(mit connection: ConnectionManager) async {
        guard kannVerbinden, let url = serverURL else { return }
        verbindeFehler = nil
        OnboardingStatus.markiereGesehen()
        if !gepruefterKey.isEmpty {
            await connection.connect(serverURL: url.absoluteString, apiKey: gepruefterKey)
            if case .error(let meldung) = connection.state {
                verbindeFehler = meldung
                abgelehntesZertifikat = connection.pendingCertificateRefusal
            }
        } else if let token = oauthSessionToken, !token.isEmpty {
            do {
                try await connection.connectWithOAuth(serverURL: url.absoluteString, sessionToken: token)
            } catch {
                verbindeFehler = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                abgelehntesZertifikat = connection.pendingCertificateRefusal ?? ServerTrust.refused(in: error)
            }
        }
    }
}
