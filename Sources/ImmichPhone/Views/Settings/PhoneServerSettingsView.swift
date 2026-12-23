import SwiftUI
import SwiftData

/// Unterseite „Konto & Server“: Verbindungsdetails und geschütztes Abmelden.
struct PhoneServerSettingsView: View {
    let photoFeed: PhonePhotoFeed
    let orte: PhoneOrtsModell
    let offlineGroesse: String
    let offlineAnzahl: Int

    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext

    @State private var zeigtAbmeldeFrage = false
    @State private var zeigtAbmeldeUploadWarnung = false
    @State private var ausstehendeUploadsWarnungAnzahl = 0

    private var driveService: PhoneDriveService { PhoneDriveService.shared }

    private var status: PhoneServerStatus {
        PhoneServerStatus.from(connection.state)
    }

    private var serverAdresse: String {
        let adresse = connection.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return adresse.isEmpty ? String(localized: "not set up") : adresse
    }

    var body: some View {
        List {
            Section {
                // `HStack` statt `LabeledContent` + `.allowsHitTesting(false)`:
                // verhindert den iOS-List-Höhen- und URL-Antipp-Bug aus der Sichtprüfung.
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Address")
                    Spacer(minLength: 8)
                    Text(verbatim: serverAdresse)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .allowsHitTesting(false)
                }

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Status")
                    Spacer(minLength: 8)
                    Image(systemName: status.symbol)
                        .foregroundStyle(status.istVerbunden ? Marke.akzent : Color.secondary)
                    Text(status.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Connection")
            }

            Section {
                Button(role: .destructive) {
                    Task {
                        let pending = await driveService.filesWaitingInUpload()
                        if pending > 0 {
                            ausstehendeUploadsWarnungAnzahl = pending
                            zeigtAbmeldeUploadWarnung = true
                        } else {
                            zeigtAbmeldeFrage = true
                        }
                    }
                } label: {
                    Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("To sign in again, you’ll need the server address and API key.")
                    .font(.caption)
            }
        }
        .navigationTitle("Account & Server")
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            String(localized: "Pending uploads in Files"),
            isPresented: $zeigtAbmeldeUploadWarnung
        ) {
            Button(String(localized: "Continue Anyway"), role: .destructive) {
                zeigtAbmeldeFrage = true
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "\(ausstehendeUploadsWarnungAnzahl) file(s) in the Files app are still waiting to upload. Signing out will remove them from the Files location."))
        }
        .sheet(isPresented: $zeigtAbmeldeFrage) {
            PhoneAbmeldeBlatt(
                serverAdresse: serverAdresse,
                offlineGroesse: offlineGroesse,
                offlineAnzahl: offlineAnzahl,
                abmelden: { auchOriginale in
                    zeigtAbmeldeFrage = false
                    Task { await abmelden(auchOriginale: auchOriginale) }
                },
                abbrechen: { zeigtAbmeldeFrage = false }
            )
        }
    }

    private func abmelden(auchOriginale: Bool) async {
        await driveService.removeOnDisconnect()
        await AccountDataPurge.abmeldenUndAufraeumen(
            umfang: AccountDataPurge.Umfang(offlineOriginale: auchOriginale),
            connection: connection,
            container: modelContext.container
        )
        photoFeed.leere()
        orte.leere()
    }
}
