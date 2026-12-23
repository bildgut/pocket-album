import SwiftUI
import SwiftData

/// Kompakte Übersichtsseite des Reiters „Einstellungen“ nach Apple HIG.
/// Alle Detailregler liegen thematisch geordnet in den 4 Unterseiten unter
/// `Views/Settings/` (sowie `PhoneOfflineQuellenView` und `PhoneLizenzenView`).
struct PhoneSettingsView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext

    let photoFeed: PhonePhotoFeed
    let orte: PhoneOrtsModell

    @Query(sort: \OfflinePin.pinnedAt) private var pins: [OfflinePin]

    private struct KennzahlSchluessel: Equatable {
        let pinIds: [String]
        let syncAktiv: Bool
    }

    @State private var quellen: [PhoneOfflineQuelle] = []
    @State private var zusammenfassung = PhoneStorageSummary(eintraege: [])
    @State private var berechnungsLauf: UInt64 = 0
    @State private var zeigtVorspann = false
    @State private var wartendeUploads = 0

    @AppStorage(PhoneSuchIndex.aktivKey, store: AppEnvironment.defaults)
    private var lokalerSuchIndexAktiv = false

    private var driveService: PhoneDriveService { PhoneDriveService.shared }
    private var colorwayStore: PhoneColorwayStore { PhoneColorwayStore.shared }

    private var status: PhoneServerStatus {
        PhoneServerStatus.from(connection.state)
    }

    private var serverHostAnzeige: String {
        let raw = connection.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return String(localized: "not set up") }
        if let url = URL(string: raw), let host = url.host, !host.isEmpty {
            return host
        }
        return raw
    }

    private var orteKurzstatus: String {
        if lokalerSuchIndexAktiv && orte.suchIndex != nil {
            return String(localized: "Index active")
        }
        if let katalog = orte.katalog, !katalog.laender.isEmpty {
            return String(localized: "\(katalog.laender.count) countries")
        }
        return ""
    }

    var body: some View {
        NavigationStack {
            List {
                // 1. Konto & Server (kompakte Kopfzeile; Abmelden liegt auf der Unterseite)
                Section {
                    NavigationLink {
                        PhoneServerSettingsView(
                            photoFeed: photoFeed,
                            orte: orte,
                            offlineGroesse: zusammenfassung.gesamtGroesse,
                            offlineAnzahl: quellen.count
                        )
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: status.symbol)
                                .font(.title3)
                                .foregroundStyle(status.istVerbunden ? Marke.akzent : Color.secondary)
                                .frame(width: 30)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: serverHostAnzeige)
                                    .font(.headline)
                                    .lineLimit(1)
                                    .allowsHitTesting(false)
                                Text(status.text)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                // 2. Mediathek & Speicher
                Section("Library & Storage") {
                    NavigationLink {
                        PhoneOfflineQuellenView()
                    } label: {
                        LabeledContent {
                            Text(PhoneOfflineQuellen.zusammenfassung(quellen))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Offline", systemImage: "arrow.down.circle")
                        }
                    }

                    NavigationLink {
                        PhoneSucheUndOrteSettingsView(orte: orte)
                    } label: {
                        LabeledContent {
                            if !orteKurzstatus.isEmpty {
                                Text(orteKurzstatus)
                                    .foregroundStyle(.secondary)
                            }
                        } label: {
                            Label("Search & Places", systemImage: "magnifyingglass")
                        }
                    }
                }

                // 3. Import & Integration
                Section("Import & Integration") {
                    NavigationLink {
                        PhoneImportUndDateienSettingsView()
                    } label: {
                        LabeledContent {
                            if wartendeUploads > 0 {
                                Text(verbatim: "\(wartendeUploads)")
                                    .monospacedDigit()
                                    .foregroundStyle(.orange)
                            } else {
                                Text(driveService.isEnabled ? String(localized: "On") : String(localized: "Off"))
                                    .foregroundStyle(.secondary)
                            }
                        } label: {
                            Label("Import & Files", systemImage: "folder.badge.plus")
                        }
                    }
                }

                // 4. App
                Section("App") {
                    NavigationLink {
                        PhoneDarstellungSettingsView()
                    } label: {
                        LabeledContent {
                            Text(colorwayStore.active.displayName)
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Display", systemImage: "paintbrush")
                        }
                    }
                }

                // 5. Über Pocket Album
                Section("About") {
                    Button {
                        zeigtVorspann = true
                    } label: {
                        Label(OnboardingTexts.vorspannErneut, systemImage: "sparkles")
                    }

                    NavigationLink {
                        PhoneLizenzenView()
                    } label: {
                        Label(PhoneLizenzenView.titel, systemImage: "doc.text")
                    }

                    LabeledContent("Version") {
                        Text(Self.versionText)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
        }
        .phoneOfflineProgressBanner()
        .fullScreenCover(isPresented: $zeigtVorspann) {
            OnboardingVorspann(letzterKnopf: OnboardingTexts.fertigKnopf) { zeigtVorspann = false }
        }
        .task(id: KennzahlSchluessel(pinIds: pins.map(\.pinId), syncAktiv: OfflineSyncProgress.shared.isActive)) {
            await kennzahlenNeuBerechnen()
        }
        .task {
            await aktualisiereDateienStatus()
        }
    }

    private func aktualisiereDateienStatus() async {
        await driveService.refreshDomainStatus()
        wartendeUploads = await driveService.filesWaitingInUpload()
    }

    private static let versionText: String = {
        let info = Bundle.main.infoDictionary
        let kurz = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch (kurz?.isEmpty == false ? kurz : nil, build?.isEmpty == false ? build : nil) {
        case let (k?, b?): return "\(k) (\(b))"
        case let (k?, nil): return k
        case let (nil, b?): return String(localized: "Build \(b)")
        case (nil, nil):    return String(localized: "unknown")
        }
    }()

    private func kennzahlenNeuBerechnen() async {
        guard !pins.isEmpty else {
            quellen = []
            zusammenfassung = PhoneStorageSummary(eintraege: [])
            return
        }
        berechnungsLauf &+= 1
        let meinLauf = berechnungsLauf
        let speicher = OfflineWahlSpeicher()
        let ergebnis = await PhoneOfflineQuellen.berechne(
            pins.map { PhoneOfflineQuellen.Schnappschuss($0, speicher: speicher) },
            container: modelContext.container
        )
        guard meinLauf == berechnungsLauf else { return }
        quellen = ergebnis
        zusammenfassung = PhoneStorageSummary(eintraege: ergebnis.map(\.eintrag))
    }
}
