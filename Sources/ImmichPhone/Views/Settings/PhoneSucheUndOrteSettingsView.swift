import SwiftUI

/// Unterseite „Suche & Orte“: Orte-Katalog und opt-in lokaler Suchindex.
struct PhoneSucheUndOrteSettingsView: View {
    let orte: PhoneOrtsModell

    @Environment(ConnectionManager.self) private var connection

    @AppStorage(PhoneSuchIndex.aktivKey, store: AppEnvironment.defaults)
    private var lokalerSuchIndexAktiv = false

    var body: some View {
        List {
            Section {
                Button {
                    guard let client = connection.apiClient else { return }
                    let personenErlaubt = connection.keyRechte.darf("person.read")
                    Task {
                        async let katalogNeu: Void = orte.aktualisieren(apiClient: client, neuEinlesen: true)
                        async let einstiegeNeu: Void = orte.ladeEinstiege(
                            apiClient: client,
                            personenErlaubt: personenErlaubt,
                            erzwungen: true
                        )
                        _ = await (katalogNeu, einstiegeNeu)
                    }
                } label: {
                    HStack {
                        Label("Reload Places", systemImage: "arrow.clockwise")
                        Spacer()
                        if orte.baut {
                            ProgressView()
                        }
                    }
                }
                .disabled(orte.baut || connection.apiClient == nil || connection.state.isOffline)
            } header: {
                Text("Places Catalog")
            } footer: {
                Text(katalogFusszeile)
                    .font(.caption)
            }

            Section {
                Toggle(
                    String(localized: "Local People & Places Index"),
                    isOn: $lokalerSuchIndexAktiv
                )
                .onChange(of: lokalerSuchIndexAktiv) { _, neu in
                    orte.setzeSuchIndexAktiv(neu, apiClient: connection.apiClient)
                }

                if lokalerSuchIndexAktiv {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(suchIndexStatusText)
                            .font(.caption)
                            .foregroundStyle(orte.suchIndexFehler != nil ? Color.orange : Color.secondary)
                        Spacer()
                        if orte.suchIndexLaeuft {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    Button {
                        guard let client = connection.apiClient else { return }
                        orte.suchIndexAktualisieren(apiClient: client, voll: true)
                    } label: {
                        Label("Rebuild Search Index", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(orte.suchIndexLaeuft || connection.apiClient == nil || connection.state.isOffline)
                }
            } header: {
                Text("Local Search Index")
            } footer: {
                Text("The local index speeds up people, city and year chips for large libraries and offline use.")
                    .font(.caption)
            }
        }
        .navigationTitle("Search & Places")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var katalogFusszeile: String {
        guard let katalog = orte.katalog else {
            return String(localized: "Not loaded yet.")
        }
        let laender = String(localized: "\(katalog.laender.count) countries")
        if let am = katalog.aufgebautAm {
            return String(localized: "\(laender), loaded \(am.formatted(.relative(presentation: .named))).")
        }
        return String(localized: "\(laender), the last run was incomplete.")
    }

    private var suchIndexStatusText: String {
        if let fortschritt = orte.suchIndexFortschritt {
            if let gesamt = fortschritt.gesamt, gesamt > 0 {
                return String(localized: "Indexing \(fortschritt.geladen.formatted()) / \(gesamt.formatted())…")
            }
            if fortschritt.istDelta {
                return String(localized: "Updating index (\(fortschritt.geladen.formatted()))…")
            }
            return String(localized: "Indexing \(fortschritt.geladen.formatted())…")
        }
        if let fehler = orte.suchIndexFehler {
            return String(localized: "Index error: \(fehler)")
        }
        guard let index = orte.suchIndex else {
            return String(localized: "Not built yet.")
        }
        let groesse = orte.suchIndexGroesseBytes.map {
            ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
        } ?? "–"
        let zeit = index.aufgebautAm.formatted(.relative(presentation: .named))
        return String(localized: "\(index.anzahl.formatted()) items · \(groesse) · \(zeit)")
    }
}
