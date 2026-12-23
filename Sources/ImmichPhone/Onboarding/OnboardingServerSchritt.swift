import AuthenticationServices
import SwiftUI
import UIKit

private final class FixedWebAuthPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor

    init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }
}

@MainActor
final class PhoneWebAuthCoordinator {
    static let shared = PhoneWebAuthCoordinator()
    private var activeSession: ASWebAuthenticationSession?
    private var activeContext: FixedWebAuthPresentationContext?

    private static func resolveAnchor() -> ASPresentationAnchor? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let foreground = scenes.first(where: { $0.activationState == .foregroundActive }),
           let window = foreground.windows.first(where: \.isKeyWindow) ?? foreground.windows.first {
            return window
        }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first {
            return window
        }
        if let scene = scenes.first {
            return UIWindow(windowScene: scene)
        }
        return nil
    }

    func startOAuth(using modell: PhoneEinrichtung) async {
        do {
            let (attempt, authURL) = try await modell.starteOAuthAutorisierung()
            guard let callbackURL = try await authenticate(url: authURL) else {
                return
            }
            _ = await modell.schliesseOAuthAb(callbackURL: callbackURL, attempt: attempt)
        } catch {
            modell.setzeOAuthFehler(error)
        }
    }

    func startPasskey(using modell: PhoneEinrichtung) async {
        do {
            let (attempt, authURL) = try modell.startePasskeyAutorisierung()
            guard let callbackURL = try await authenticate(url: authURL) else {
                return
            }
            _ = await modell.schliessePasskeyAb(callbackURL: callbackURL, attempt: attempt)
        } catch {
            modell.setzeOAuthFehler(error)
        }
    }

    private func authenticate(url: URL) async throws -> URL? {
        guard let anchor = Self.resolveAnchor() else {
            throw OAuthError.invalidProviderURL
        }
        let context = FixedWebAuthPresentationContext(anchor: anchor)
        return try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: OAuthAttempt.callbackScheme
            ) { callbackURL, error in
                Task { @MainActor in
                    self.activeSession = nil
                    self.activeContext = nil
                }
                if let error {
                    if let authError = error as? ASWebAuthenticationSessionError,
                       authError.code == .canceledLogin {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(throwing: error)
                    }
                    return
                }
                continuation.resume(returning: callbackURL)
            }
            session.presentationContextProvider = context
            session.prefersEphemeralWebBrowserSession = false
            activeContext = context
            activeSession = session
            if !session.start() {
                activeContext = nil
                activeSession = nil
                continuation.resume(throwing: OAuthError.invalidProviderURL)
            }
        }
    }
}

/// Schritt 1: Server-Adresse, geprüft schon beim Tippen.
struct OnboardingServerSchritt: View {
    @Bindable var modell: PhoneEinrichtung
    @State private var eingabe = ""
    /// Die nächste Änderung stammt aus „Einfügen“: sofort prüfen statt abzuwarten.
    @State private var eingefuegt = false
    @State private var oauthLaeuft = false
    @State private var passkeyLaeuft = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let farben = OnboardingFarben(scheme)
        OnboardingSchrittRahmen(
            schritt: OnboardingTexts.schritt1,
            titel: OnboardingTexts.serverTitel,
            text: OnboardingTexts.serverText,
            knopf: OnboardingTexts.weiter,
            knopfAktiv: modell.serverURL != nil,
            knopfArbeitet: false,
            aktion: { modell.schritt = .key }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // Platzhalter als String-Konstante: ein URL-artiges Literal würde
                // SwiftUI zum Link machen und den Tipp aufs Feld schlucken (CLAUDE.md).
                OnboardingFeld(platzhalter: OnboardingTexts.serverPlatzhalter, text: $eingabe, tastatur: .URL) {
                    if modell.server == .prueft {
                        ProgressView().controlSize(.small)
                    } else {
                        // `PasteButton` statt `UIPasteboard`: Der Systemknopf liefert ohne
                        // die Rückfrage „… möchte einfügen“.
                        PasteButton(payloadType: String.self) { texte in
                            guard let text = texte.first else { return }
                            Task { @MainActor in
                                eingefuegt = true
                                eingabe = ServerAdresse.ausZwischenablage(text)
                            }
                        }
                        .labelStyle(.titleOnly)
                        .buttonBorderShape(.capsule)
                        .font(.footnote.weight(.semibold))
                        .tint(farben.text)
                    }
                }
                .onChange(of: eingabe) { _, neu in
                    if eingefuegt {
                        eingefuegt = false
                        modell.serverEingefuegt(neu)
                    } else {
                        modell.serverEingabeGeaendert(neu)
                    }
                }
                .onSubmit { Task { await modell.pruefeServer(eingabe) } }

                status(farben)
                    .font(.footnote)
                    .animation(.snappy, value: modell.server)

                if modell.oauthVerfuegbar {
                    Button {
                        guard !oauthLaeuft else { return }
                        oauthLaeuft = true
                        Task {
                            await PhoneWebAuthCoordinator.shared.startOAuth(using: modell)
                            oauthLaeuft = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if oauthLaeuft {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "person.badge.key.fill")
                            }
                            Text(verbatim: modell.oauthButtonText)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(farben.text)
                    .foregroundStyle(farben.knopfText)
                    .disabled(oauthLaeuft || passkeyLaeuft)
                    .padding(.top, 4)
                }

                if modell.passkeyVerfuegbar {
                    Button {
                        guard !passkeyLaeuft else { return }
                        passkeyLaeuft = true
                        Task {
                            await PhoneWebAuthCoordinator.shared.startPasskey(using: modell)
                            passkeyLaeuft = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if passkeyLaeuft {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "person.badge.key")
                            }
                            Text(verbatim: String(localized: "Sign in with Passkey"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(oauthLaeuft || passkeyLaeuft)
                    .padding(.top, 4)
                }

                if let fehler = modell.anmeldeFehler {
                    Label {
                        Text(verbatim: fehler)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }
            }
        }
        .sheet(item: $modell.abgelehntesZertifikat) { refusal in
            PhoneCertificateSheet(
                refusal: refusal,
                onTrust: {
                    ServerTrust.trust(refusal.sha256, for: refusal.server)
                    ServerTrust.saveToStore()
                    modell.abgelehntesZertifikat = nil
                    Task { await modell.pruefeServer(eingabe) }
                },
                onCancel: {
                    modell.abgelehntesZertifikat = nil
                }
            )
        }
    }

    @ViewBuilder private func status(_ farben: OnboardingFarben) -> some View {
        switch modell.server {
        case .gefunden(_, let version):
            Label {
                Text(verbatim: OnboardingTexts.serverGefunden(version.description))
            } icon: {
                Image(systemName: "checkmark.circle.fill")
            }
            .foregroundStyle(farben.erfolg)
            .transition(.move(edge: .top).combined(with: .opacity))
        case .zuAlt(let version):
            Label {
                Text(verbatim: OnboardingTexts.serverZuAlt(version.description))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(.orange)
        case .keinImmich:
            Label(OnboardingTexts.serverKeinImmich, systemImage: "questionmark.circle")
                .foregroundStyle(.orange)
        case .nichtErreichbar:
            Label(OnboardingTexts.serverNichtErreichbar, systemImage: "wifi.slash")
                .foregroundStyle(.orange)
        case .leer, .prueft:
            EmptyView()
        }
    }
}
