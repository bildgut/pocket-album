import SwiftUI
import SwiftData

/// Der Reiter „Einstellungen": woran das Telefon hängt, was es belegt, und der Weg
/// zurück.
///
/// Bis hierher hatte der Client **keinen Ausweg**: keine Anzeige des Servers, keine
/// Übersicht der Offline-Alben, und vor allem keine Möglichkeit, sich abzumelden
/// oder den Server zu wechseln. Lief der API-Schlüssel ab, half nur Neuinstallieren.
///
/// Das Gegenstück am Mac ist `Sources/ImmichMac/Views/OfflineAlbumsSettingsSection.swift`.
/// Übernommen ist von dort das Vorgehen (Schnappschuss der Vermerke, Zahlen im
/// `Task.detached`, Neurechnen nach jedem Lauf), **nicht** der Code: Die Rechnung
/// selbst steht hier in ``PhoneStorageSummary`` und ist damit geprüft, während sie
/// am Mac im View-Body sitzt. Die Mac-Datei bleibt unverändert.
///
/// **Das Abmelden ist inzwischen im Simulator ausgelöst worden**, beide Wege, auf
/// einem eigens dafür gestarteten Gerät und mit vorher gesichertem API-Schlüssel —
/// woran der erste Anlauf gescheitert war. Ohne Ankreuzen fielen 579 von 580 Alben,
/// stehen blieben genau das gepinnte Album, seine 14 Fotos und deren 56 MB; der
/// Nuke-Cache ging von 9,5 MB auf 0. Mit Ankreuzen fiel alles, auch die 56 MB.
/// Die Zahlen stammen aus dem Store und vom Dateisystem, nicht aus der Oberfläche.
///
/// Dass die Rückfrage existiert, ist kein Feinschliff, sondern der eigentliche
/// Schutz: Ein Abmelden auf einen einzigen Fingertipp wäre hier ein Fehler.
struct PhoneSettingsView: View {

    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext

    /// Der Fotos-Reiter, damit das Abmelden seine Seiten verwerfen kann.
    ///
    /// Hereingereicht statt als eigener `@State`: Er gehört `PhoneRootView`, und
    /// beide Reiter müssen denselben meinen — sonst leert dieser Reiter eine
    /// zweite, unbeteiligte Liste und die sichtbare bliebe stehen.
    let photoFeed: PhonePhotoFeed

    /// Der Orte-Reiter — für „Orte neu einlesen" und damit das Abmelden seinen
    /// Katalog löscht. Hereingereicht aus demselben Grund wie `photoFeed`.
    let orte: PhoneOrtsModell

    /// Die Vermerke selbst kommen live aus SwiftData — verschwindet einer durch
    /// „Freigeben", verschwindet die Zeile ohne Zutun, und das `.task(id:)` unten
    /// rechnet die Summe neu.
    @Query(sort: \OfflinePin.pinnedAt) private var pins: [OfflinePin]

    private struct KennzahlSchluessel: Equatable {
        let pinIds: [String]
        let syncAktiv: Bool
    }

    /// Die Zahlen zu den Vermerken. Außerhalb des View-Bodys berechnet: Jede Zeile
    /// kostet einen Fetch über alle Assets mit lokaler Datei.
    @State private var quellen: [PhoneOfflineQuelle] = []
    @State private var zusammenfassung = PhoneStorageSummary(eintraege: [])

    /// Zählt jede Neuberechnung hoch. Ein Lauf, der nach seinem `await` eine andere
    /// Zahl vorfindet, wurde überholt und verwirft sein Ergebnis — siehe
    /// ``kennzahlenNeuBerechnen()``.
    @State private var berechnungsLauf: UInt64 = 0
    @State private var zeigtAbmeldeFrage = false
    @State private var zeigtVorspann = false
    @State private var wartendeUploads = 0
    @State private var zeigtDateienDeaktivierenWarnung = false
    @State private var zeigtAbmeldeUploadWarnung = false
    @State private var ausstehendeUploadsWarnungAnzahl = 0

    @AppStorage(PhoneReiterWahl.startReiterSchluessel, store: AppEnvironment.defaults)
    private var startReiterRohwert: String = PhoneReiter.fotos.rawValue

    @AppStorage(PhoneDateScrollerMetrics.showsDateScrollerKey, store: AppEnvironment.defaults)
    private var showsDateScroller: Bool = true

    @AppStorage(PhoneLivePhotoController.stillDefaultsKey, store: AppEnvironment.defaults)
    private var livePhotosStill: Bool = false

    @AppStorage(PhoneImportEinstellungen.nurWLANKey, store: AppEnvironment.defaults)
    private var importNurWLAN = true

    @AppStorage(HDRImageDecoder.enabledKey, store: AppEnvironment.defaults)
    private var showHDR = true

    @AppStorage(PhoneSuchIndex.aktivKey, store: AppEnvironment.defaults)
    private var lokalerSuchIndexAktiv = false

    private var driveService: PhoneDriveService { PhoneDriveService.shared }
    private var colorwayStore: PhoneColorwayStore { PhoneColorwayStore.shared }

    private var status: PhoneServerStatus {
        PhoneServerStatus.from(connection.state)
    }

    var body: some View {
        NavigationStack {
            List {
                serverAbschnitt
                offlineAbschnitt
                appleImportAbschnitt
                dateienUndMessagesAbschnitt
                darstellungAbschnitt
                orteAbschnitt
                versionAbschnitt
            }
            .navigationTitle("Settings")
        }
        .phoneOfflineProgressBanner()
        // An der Ansicht, nicht an der Listenzeile: Eine Zeile wird beim Reiterwechsel
        // und beim Drehen neu aufgebaut, ein dort hängendes Cover mit ihr.
        .fullScreenCover(isPresented: $zeigtVorspann) {
            OnboardingVorspann(letzterKnopf: OnboardingTexts.fertigKnopf) { zeigtVorspann = false }
        }
        // Die IDs statt `pins.count` wie am Mac, kombiniert mit `OfflineSyncProgress.isActive`,
        // damit Öffnen und Sync-Abschluss nicht zwei parallele Läufe anstoßen.
        .task(id: KennzahlSchluessel(pinIds: pins.map(\.pinId), syncAktiv: OfflineSyncProgress.shared.isActive)) {
            await kennzahlenNeuBerechnen()
        }
        .task {
            await aktualisiereDateienStatus()
        }
        .alert(
            String(localized: "Remove pending uploads?"),
            isPresented: $zeigtDateienDeaktivierenWarnung
        ) {
            Button(String(localized: "Disable"), role: .destructive) {
                Task {
                    await driveService.disable()
                    await aktualisiereDateienStatus()
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "\(ausstehendeUploadsWarnungAnzahl) file(s) in the Files app are still waiting to upload. Disabling will remove them from the Files location."))
        }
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
                offlineGroesse: zusammenfassung.gesamtGroesse,
                offlineAnzahl: quellen.count,
                abmelden: { auchOriginale in
                    zeigtAbmeldeFrage = false
                    Task { await abmelden(auchOriginale: auchOriginale) }
                },
                abbrechen: { zeigtAbmeldeFrage = false }
            )
        }
    }

    // MARK: - Server

    /// Zwei schlichte `HStack`-Zeilen statt `LabeledContent`.
    ///
    /// Befund aus der Sichtprüfung: Mit `LabeledContent` wuchs die Karte dieses
    /// Abschnitts im Simulator auf gut die dreifache Höhe — unter den beiden Zeilen
    /// klaffte ein leeres Feld von ~400 pt, das den Rest der Liste unter den
    /// Bildschirmrand schob. Ein `HStack` mit `Spacer()` legt dieselben zwei Zeilen
    /// ohne diesen Effekt.
    private var serverAbschnitt: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Address")
                Spacer(minLength: 8)
                // `Text(verbatim:)` mit einer `String`-Konstante, KEIN Literal:
                // SwiftUI parst `Text`-Literale als Markdown und macht aus etwas,
                // das wie eine URL aussieht, einen `Link` (siehe `PhoneAlbumTile`
                // und den Kopf von `PhoneAlbumDetailView`).
                //
                // Befund aus der Sichtprüfung: Das allein genügte hier NICHT. Auch
                // als `String` übergeben blieb die Adresse antippbar — ein Tipp
                // genau auf die Zeichen sprang aus dem Reiter zurück zu „Alben"
                // (ein Tipp auf die Beschriftung „Adresse" links daneben und auf
                // die Zeile „Zustand" darunter tat dagegen nichts; damit ist es
                // die Adresse selbst und nicht die Zeile). Die Erklärung liegt
                // unterhalb von Markdown: Der Text sieht wie eine URL aus, und
                // etwas im Zusammenspiel von `List` und `Text` erkennt sie.
                // `.allowsHitTesting(false)` nimmt der Zeichenfolge die
                // Antippbarkeit — anzeigen soll sie hier ohnehin nur.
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
        } header: {
            Text("Account & Server")
        } footer: {
            Text(abmeldeFusszeile)
                .font(.caption)
        }
    }

    /// Aus dem Keychain, nicht aus `apiClient.baseURL`: Der Client fehlt in genau den
    /// Zuständen, in denen die Adresse am interessantesten ist. Leer kann sie hier
    /// trotzdem sein (abgemeldet) — dann steht ein Platzhalter statt einer leeren
    /// Zeile.
    private var serverAdresse: String {
        let adresse = connection.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return adresse.isEmpty ? String(localized: "not set up") : adresse
    }

    // MARK: - Offline

    /// Eine Zeile statt der früheren Abschnitte „Letzte Tage“ und „Offline-Alben“:
    /// Alle Quellen, ihre Reihenfolge und Qualität verwaltet die Seite „Offline“.
    private var offlineAbschnitt: some View {
        Section {
            NavigationLink {
                PhoneOfflineQuellenView()
            } label: {
                LabeledContent {
                    Text(PhoneOfflineQuellen.zusammenfassung(quellen))
                        .monospacedDigit()
                } label: {
                    Label("Offline", systemImage: "arrow.down.circle")
                }
            }
        } footer: {
            Text("Favorites, recent days, people and albums you keep on this iPhone.")
        }
    }

    // MARK: - Apple-Fotos-Import

    @ViewBuilder
    private var appleImportAbschnitt: some View {
        let gate = ScopeActionGate(rechte: connection.keyRechte)
        if gate.canUploadAssets {
            Section {
                Toggle(
                    String(localized: "Upload on Wi-Fi only"),
                    isOn: $importNurWLAN
                )
            } header: {
                Text(String(localized: "Apple Photos Import"))
            } footer: {
                Text(String(localized: "Warns before uploading selected Apple Photos over cellular connections."))
                    .font(.caption)
            }
        }
    }

    // MARK: - Dateien-App & iMessage

    private var dateienUndMessagesAbschnitt: some View {
        let gate = ScopeActionGate(rechte: connection.keyRechte)
        return Section {
            Toggle(
                String(localized: "Show in Files App"),
                isOn: Binding(
                    get: { driveService.isEnabled },
                    set: { newValue in
                        if newValue {
                            Task {
                                await driveService.enable(connection: connection)
                                await aktualisiereDateienStatus()
                            }
                        } else {
                            Task {
                                let pending = await driveService.filesWaitingInUpload()
                                if pending > 0 {
                                    ausstehendeUploadsWarnungAnzahl = pending
                                    zeigtDateienDeaktivierenWarnung = true
                                } else {
                                    await driveService.disable()
                                    await aktualisiereDateienStatus()
                                }
                            }
                        }
                    }
                )
            )
            .disabled(driveService.isBusy)

            Toggle(
                String(localized: "Upload folder in Files"),
                isOn: Binding(
                    get: { gate.canUploadAssets && driveService.uploadEnabled },
                    set: { newValue in
                        Task {
                            await driveService.setUploadEnabled(newValue, connection: connection)
                            await aktualisiereDateienStatus()
                        }
                    }
                )
            )
            .disabled(driveService.isBusy || !driveService.isEnabled || !gate.canUploadAssets)

            Toggle(
                String(localized: "Create albums for uploaded folders"),
                isOn: Binding(
                    get: { gate.canCreateUploadAlbum && driveService.uploadFoldersAsAlbums },
                    set: { newValue in
                        Task {
                            await driveService.setUploadFoldersAsAlbums(newValue, connection: connection)
                        }
                    }
                )
            )
            .disabled(driveService.isBusy || !driveService.isEnabled || !driveService.uploadEnabled || !gate.canCreateUploadAlbum)

            LabeledContent("Pending Uploads") {
                Text(verbatim: "\(wartendeUploads)")
                    .monospacedDigit()
                    .foregroundStyle(wartendeUploads > 0 ? Color.orange : Color.secondary)
            }

            Button {
                Task { await driveService.showInFiles() }
            } label: {
                Label("Open in Files", systemImage: "folder")
            }
            .disabled(driveService.isBusy || !driveService.isEnabled)

            if driveService.isEnabled && driveService.needsFilesEnable {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text("Still disabled in the Files app: Open Files → Browse → Edit and enable Pocket Album.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = driveService.lastError, !error.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Files App & iMessage")
        } footer: {
            if !gate.canUploadAssets {
                Text("Integrates your Immich library into the iOS Files app and shares your sign-in with the iMessage extension. Uploads require an API key with upload permission.")
                    .font(.caption)
            } else {
                Text("Integrates your Immich library and upload folder into the iOS Files app and shares your sign-in with the iMessage extension.")
                    .font(.caption)
            }
        }
    }

    private func aktualisiereDateienStatus() async {
        await driveService.refreshDomainStatus()
        wartendeUploads = await driveService.filesWaitingInUpload()
    }

    // MARK: - Darstellung

    private var darstellungAbschnitt: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text("Colorway")
                    .font(.subheadline.weight(.medium))

                HStack(spacing: 10) {
                    ForEach(PhoneColorway.allCases) { item in
                        let isSelected = colorwayStore.active == item
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                colorwayStore.select(item)
                            }
                        } label: {
                            VStack(spacing: 6) {
                                PocketAlbumSymbol(groesse: 44, colorway: item)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 44 * 0.225, style: .continuous)
                                            .strokeBorder(isSelected ? item.accent : Color.clear, lineWidth: 2.5)
                                            .padding(-3)
                                    )
                                Text(item.displayName)
                                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.displayName)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
                .sensoryFeedback(.selection, trigger: colorwayStore.active)
            }

            Toggle(
                String(localized: "Match App Icon"),
                isOn: Binding(
                    get: { colorwayStore.syncAppIcon },
                    set: { colorwayStore.setSyncAppIcon($0) }
                )
            )

            Picker("First Tab", selection: $startReiterRohwert) {
                Text("Photos").tag(PhoneReiter.fotos.rawValue)
                Text("Albums").tag(PhoneReiter.alben.rawValue)
            }

            Toggle(
                String(localized: "Date Scroller"),
                isOn: $showsDateScroller
            )

            Toggle(
                String(localized: "Play Live Photos when swiping"),
                isOn: Binding(
                    get: { !livePhotosStill },
                    set: { livePhotosStill = !$0 }
                )
            )

            Toggle(
                String(localized: "HDR Photos (EDR)"),
                isOn: $showHDR
            )
        } header: {
            Text("Display")
        } footer: {
            Text("Sets the launch tab, shows the fast date scrollbar in grids, plays a brief preview for Live Photos, and enables HDR display. For Immich v4 HDR previews (including RAW), set the server preview format to JPEG or JPEG XL instead of WebP.")
                .font(.caption)
        }
    }

    // MARK: - Orte

    /// Der manuelle Neuaufbau. Anders als der Hintergrundlauf (alle 15 Minuten
    /// beim Öffnen des Reiters) wirft er auch die gezählten Städte weg — der Weg
    /// für nachträglich geografierte oder gelöschte Fotos.
    private var orteAbschnitt: some View {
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
            Text("Places")
        } footer: {
            Text(orteFusszeile)
                .font(.caption)
        }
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

    private var orteFusszeile: String {
        let basis: String
        if let katalog = orte.katalog {
            let laender = String(localized: "\(katalog.laender.count) countries")
            if let am = katalog.aufgebautAm {
                basis = String(localized: "\(laender), loaded \(am.formatted(.relative(presentation: .named))).")
            } else {
                basis = String(localized: "\(laender), the last run was incomplete.")
            }
        } else {
            basis = String(localized: "Not loaded yet.")
        }
        if lokalerSuchIndexAktiv {
            return basis + " " + String(localized: "The local index speeds up people, city and year chips for large libraries and offline use.")
        }
        return basis
    }

    /// Räumt auf und meldet ab.
    ///
    /// Die Reihenfolge steckt in ``AccountDataPurge/abmeldenUndAufraeumen(umfang:connection:container:defaults:)``;
    /// hier steht nur der Teil, der in `Sources/Shared` nichts zu suchen hat: Der
    /// Fotos-Reiter hängt als `@State` an `PhoneRootView` und behielte sonst die
    /// Seiten des Vorkontos, weil seine Wache bei gleicher Server-URL nicht neu
    /// lädt (`PhonePhotoFeed.brauchtNeuladen`). Dasselbe gilt für den
    /// Orte-Reiter, dessen Katalog sonst die Orte des Vorkontos zeigte.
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

    private var abmeldeFusszeile: String {
        String(localized: "To sign in again, you’ll need the server address and API key.")
    }

    // MARK: - Version

    private var versionAbschnitt: some View {
        Section {
            Button(OnboardingTexts.vorspannErneut) { zeigtVorspann = true }
            LabeledContent("Version") {
                Text(Self.versionText)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            NavigationLink(PhoneLizenzenView.titel) { PhoneLizenzenView() }
        }
    }

    /// Aus dem Bundle, nicht fest verdrahtet — einmalig berechnet.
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

    // MARK: - Zahlen

    /// Schnappschuss der Vermerke, Zahlen im Hintergrund, Ergebnis zurück auf den
    /// MainActor — genau wie `OfflineAlbumsSettingsSection.refreshStats()` am Mac.
    /// `LocalFileCacheManager.status(forAssetIds:container:)` fetcht je Vermerk über
    /// alle Assets mit lokaler Datei; das gehört nicht in den View-Body.
    ///
    /// Bewusst **kein** `guard !wirdBerechnet else { return }`: Ändern sich die
    /// Vermerke (Freigeben), während ein Lauf noch rechnet, kehrte ein neuer Lauf
    /// damit wirkungslos zurück — und der alte schriebe danach sein veraltetes
    /// Ergebnis, in dem das freigegebene Album noch steht. Nachgeholt würde das von
    /// niemandem: Entpinnen stößt keinen Sync-Lauf an, erst der nächste
    /// Reiterwechsel heilte die Anzeige. Stattdessen zählt `berechnungsLauf` hoch;
    /// wer nach seinem `await` eine andere Zahl vorfindet, verwirft sein Ergebnis.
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
            container: modelContext.container)
        // Überholt? Dann gehört das Ergebnis zu einem Stand, den es nicht mehr gibt.
        guard meinLauf == berechnungsLauf else { return }
        quellen = ergebnis
        zusammenfassung = PhoneStorageSummary(eintraege: ergebnis.map(\.eintrag))
    }
}
