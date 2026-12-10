import SwiftUI

/// Optional: einmal anmelden, die App legt den Key selbst an — oder SSO / Passkey.
struct OnboardingAnmelden: View {
    @Bindable var modell: PhoneEinrichtung
    @State private var email = ""
    /// Lebt nur hier und im Aufruf. Nach Erfolg geleert; nach einem Fehlschlag
    /// bleibt es stehen, damit ein Tippfehler in der E-Mail kein Neutippen erzwingt.
    @State private var passwort = ""
    @State private var oauthLaeuft = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let farben = OnboardingFarben(scheme)
        OnboardingSchrittRahmen(
            schritt: OnboardingTexts.schritt2,
            titel: OnboardingTexts.anmeldenTitel,
            text: OnboardingTexts.anmeldenText,
            knopf: OnboardingTexts.anmeldenKnopf,
            knopfAktiv: !email.isEmpty && !passwort.isEmpty,
            knopfArbeitet: modell.anmeldungLaeuft,
            aktion: {
                let wert = passwort
                Task {
                    await modell.meldeAn(email: email, passwort: wert, geraet: UIDevice.current.name)
                    if modell.anmeldeFehler == nil { passwort = "" }
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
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
                    .disabled(oauthLaeuft || modell.anmeldungLaeuft)
                }

                OnboardingFeld(platzhalter: OnboardingTexts.email, text: $email, tastatur: .emailAddress) { EmptyView() }
                OnboardingFeld(platzhalter: OnboardingTexts.passwort, text: $passwort, sicher: true) { EmptyView() }
                Picker(selection: $modell.umfang) {
                    Text(OnboardingTexts.nurAnsehen).tag(PhoneEinrichtung.Umfang.nurAnsehen)
                    Text(OnboardingTexts.allesErlaubt).tag(PhoneEinrichtung.Umfang.voll)
                } label: {
                    EmptyView()
                }
                .pickerStyle(.segmented)
                if let fehler = modell.anmeldeFehler {
                    Label {
                        Text(verbatim: fehler)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }
                Text(OnboardingTexts.ssoHinweis)
                    .font(.caption).foregroundStyle(farben.nebentext)
                Button(OnboardingTexts.stattdessenKey) { modell.schritt = .key }
                    .font(.footnote).foregroundStyle(farben.nebentext)
            }
        }
        .sheet(item: $modell.abgelehntesZertifikat) { refusal in
            PhoneCertificateSheet(
                refusal: refusal,
                onTrust: {
                    ServerTrust.trust(refusal.sha256, for: refusal.server)
                    ServerTrust.saveToStore()
                    modell.abgelehntesZertifikat = nil
                },
                onCancel: {
                    modell.abgelehntesZertifikat = nil
                }
            )
        }
    }
}
