import SwiftData
import SwiftUI

/// Steuerlogik, wann der Reiter „Fotos“ beim Kaltstart nahtlos die lokal
/// vorgehaltenen „Letzte Tage offline“-Fotos statt eines Lade-Spinners zeigt.
enum PhonePhotoFeedStartzustand {
    static func zeigeLokaleVorschau(
        istOffline: Bool,
        zuletztTage: Int,
        hatLokaleZuletztFotos: Bool,
        feedLeer: Bool,
        hatJeGeladen: Bool,
        filter: PhoneFeedFilter
    ) -> Bool {
        if istOffline && zuletztTage > 0 { return true }
        return !istOffline
            && zuletztTage > 0
            && hatLokaleZuletztFotos
            && feedLeer
            && !hatJeGeladen
            && filter == .alle
    }
}

/// Der Reiter „Fotos": die ganze Mediathek als dynamisches Fotoraster mit
/// Tagesüberschriften, seitenweise nachgeladen, samt Pinch-Spaltenzahl,
/// Liquid-Glass-Datumsscroller und In-Place-Einzelbild.
///
/// Zeigt nur an — der Zustand (geladene Seiten, Fehler, „noch mehr da?") liegt
/// in `PhonePhotoFeed`, das `PhoneRootView` als `@State` hält, damit ein
/// Reiterwechsel weder Seiten noch Scrollposition verliert.
struct PhonePhotoFeedView: View {

    private struct FeedLadeSchluessel: Equatable {
        let basis: URL
        let istOffline: Bool
    }

    var feed: PhonePhotoFeed

    /// Wird von `PhoneRootView` aus demselben `connection.apiClient`
    /// hereingereicht, unter dem dort auch der `AlbumManager` gebaut wird —
    /// diese Ansicht soll nicht selbst entscheiden, ob es einen Client gibt.
    let apiClient: ImmichAPIClient

    var alben: [Album] = []

    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext
    @State private var hatLokaleZuletztFotos = false
    @State private var collageAuswahl = PhoneCollageAuswahl()
    @State private var collageAnfrage: PhoneCollageAnfrage?
    @State private var zeigtQuickPicker = false
    @State private var zeigtReiseImport = false

    /// Dieser Reiter lädt **ausschließlich** über `searchAssets` vom Server und
    /// hat keinen Cache — anders als das Albumraster, das aus SwiftData
    /// zeichnen kann. Ohne Netz gibt es hier also nichts zu holen, und ein
    /// Versuch endet nach dem Zeitlimit mit einer englischen Systemmeldung
    /// („The request timed out"), die dem Nutzer nichts sagt. Besser gar nicht
    /// erst anfragen und den Grund nennen.
    private var istOffline: Bool { connection.state.isOffline }

    private var zeigtLokaleVorschau: Bool {
        PhonePhotoFeedStartzustand.zeigeLokaleVorschau(
            istOffline: istOffline,
            zuletztTage: ZuletztOffline.tage(),
            hatLokaleZuletztFotos: hatLokaleZuletztFotos,
            feedLeer: feed.eintraege.isEmpty,
            hatJeGeladen: feed.hatJeGeladen,
            filter: feed.filter
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                // Ohne Netz (und beim Kaltstart bis Seite 1 des Feeds eintrifft)
                // nahtlos die lokal gespeicherten „Letzte Tage offline“-Fotos zeigen.
                if zeigtLokaleVorschau {
                    PhoneZuletztInhalt()
                } else {
                    PhoneFeedScrollContainer(
                        feed: feed,
                        apiClient: apiClient,
                        istOffline: istOffline,
                        auswahl: istOffline ? nil : collageAuswahl
                    ) {
                        leerzustand
                    }
                }
            }
            .navigationTitle("Photos")
            .navigationBarTitleDisplayMode(.inline)
            // `safeAreaInset` statt eines Kopfes *im* `ScrollView`: Der
            // Umschalter soll stehen bleiben. Im Raster scrollte er nach oben
            // weg, und tief im Feld käme man nur noch über einen langen Weg
            // zurück an ihn heran. Er sitzt zudem über den angehefteten
            // Tagesüberschriften, nicht zwischen ihnen.
            //
            // **Nach dem `.overlay`, nicht davor.** Der Leerzustand deckt das
            // Raster ab; läge der Umschalter darunter, verdeckte ihn genau der
            // Zustand, aus dem er herausführt — „Keine Videos" ohne die
            // Möglichkeit, zurück auf „Alle" zu tippen.
            .safeAreaInset(edge: .top, spacing: 0) {
                if istOffline, ZuletztOffline.tage() > 0 {
                    // Statt des (ohne Netz gesperrten) Umschalters ein Hinweis,
                    // was hier zu sehen ist — sonst wirkte der Reiter vollständig.
                    Label(PhoneZuletztStand.offlineHinweis(tage: ZuletztOffline.tage()), systemImage: "airplane")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(.bar)
                } else {
                    filterUmschalter
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneCollageOverlayPill(auswahl: collageAuswahl) {
                    collageAnfrage = PhoneCollageAnfrage(
                        photos: collageAuswahl.inputs(aus: feed),
                        albumTitle: nil
                    )
                }
            }
            .toolbar(collageAuswahl.istAktiv ? .hidden : .visible, for: .tabBar)
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: collageAuswahl.istAktiv)
            .refreshable {
                await feed.ladeVonVorne(apiClient: apiClient)
            }
            .fullScreenCover(item: $collageAnfrage) { anfrage in
                PhoneBentoCollageSheet(
                    photos: anfrage.photos,
                    albumTitle: anfrage.albumTitle,
                    apiClient: apiClient,
                    onDone: { collageAuswahl.beende() },
                    onPhotosChanged: { collageAuswahl.sync(ids: $0) }
                )
            }
            .toolbar {
                let gate = ScopeActionGate(rechte: connection.keyRechte)
                if gate.canUploadAssets && !istOffline {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                zeigtQuickPicker = true
                            } label: {
                                Label(String(localized: "Pick Photos…"), systemImage: "photo.on.rectangle.angled")
                            }

                            Button {
                                zeigtReiseImport = true
                            } label: {
                                Label(String(localized: "New on This iPhone…"), systemImage: "iphone.and.arrow.forward")
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(String(localized: "Import from Apple Photos"))
                    }
                }
            }
            .phoneQuickImport(
                isPresented: $zeigtQuickPicker,
                apiClient: apiClient,
                targetAlbumId: nil
            ) { summary in
                if summary.hatAenderungen {
                    Task { await feed.ladeVonVorne(apiClient: apiClient) }
                }
            }
            .sheet(isPresented: $zeigtReiseImport) {
                let gate = ScopeActionGate(rechte: connection.keyRechte)
                PhoneAppleImportSheet(
                    apiClient: apiClient,
                    festesZielAlbum: nil,
                    verfuegbareAlben: alben,
                    kannInAlbumLegen: gate.canAddToAlbum,
                    onWechselZuManuell: {
                        zeigtReiseImport = false
                        zeigtQuickPicker = true
                    },
                    onImportiert: { summary in
                        if summary.hatAenderungen {
                            Task { await feed.ladeVonVorne(apiClient: apiClient) }
                        }
                    }
                )
            }
        }
        .phoneOfflineProgressBanner()
        .onAppear {
            pruefeLokalenCache()
        }
        .onChange(of: OfflineSyncProgress.shared.isActive) { _, aktiv in
            if !aktiv {
                pruefeLokalenCache()
            }
        }
        // `id:` umfasst Basis-URL **und** Offline-Status, damit nach optimistischem
        // Kaltstart sofort geladen wird, sobald `connection.state` auf `.connected` springt.
        .task(id: FeedLadeSchluessel(basis: apiClient.baseURL, istOffline: istOffline)) {
            pruefeLokalenCache()
            guard !istOffline else { return }
            await feed.ladeFallsNoetig(apiClient: apiClient)
        }
    }

    private func pruefeLokalenCache() {
        let tage = ZuletztOffline.tage()
        guard tage > 0 else {
            hatLokaleZuletztFotos = false
            return
        }
        hatLokaleZuletztFotos = OfflinePinStore.pin(
            kind: .zuletzt,
            targetId: ZuletztOffline.targetId,
            in: modelContext
        )?.assetIds.isEmpty == false
    }

    // MARK: - Umschalter Alle / Fotos / Videos

    /// Die Auswahl liegt im `feed`, nicht in einem `@State` dieser Ansicht.
    ///
    /// Das ist keine Geschmacksfrage: Diese Ansicht wird bei jedem
    /// Reiterwechsel neu gebaut, ein `@State` fiele dabei auf seinen Startwert
    /// zurück — der Umschalter spränge auf „Alle", während `feed` weiter nur
    /// Videos hielte. Zwei Wahrheiten über dieselbe Sache; deshalb nur eine.
    ///
    /// Der Setter läuft über eine `Task`, der Umschalter springt also erst im
    /// nächsten Zeichendurchgang um. Das ist ein Sprung auf dem Hauptthread,
    /// kein Netzweg — der Abruf danach ändert an der Anzeige des Umschalters
    /// nichts mehr.
    private var filterBindung: Binding<PhoneFeedFilter> {
        Binding(
            get: { feed.filter },
            set: { neu in
                Task { await feed.setzeFilter(neu, apiClient: apiClient) }
            }
        )
    }

    private var filterUmschalter: some View {
        let nurUnbewertet = feed.auswahl.nurUnbewertet
        return HStack(spacing: 8) {
            Picker("Show", selection: filterBindung) {
                ForEach(PhoneFeedFilter.allCases) { filter in
                    // Variable statt Literal — SwiftUI parst `Text`-Literale als
                    // Markdown (siehe `PhoneAlbumTile`).
                    Text(filter.titel).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            // `Marke.akzent` statt der Systemtönung, wie überall sonst im Client.
            .tint(Marke.akzent)
            .labelsHidden()

            Button {
                let ziel: PhoneSuchAuswahl = nurUnbewertet ? .leer : PhoneSuchAuswahl.leer.mitUnbewertet(true)
                Task { await feed.setzeAuswahl(ziel, apiClient: apiClient) }
            } label: {
                Image(systemName: "star.slash")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(nurUnbewertet ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(nurUnbewertet ? Marke.akzent : Color.secondary.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(PhoneOrtsTexts.unbewertet))
            .accessibilityAddTraits(nurUnbewertet ? .isSelected : [])
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Derselbe deckende Grund wie bei den Tagesüberschriften: Der
        // Umschalter steht über scrollendem Inhalt.
        .background(.bar)
        // Offline fragt dieser Reiter grundsätzlich nicht an (siehe
        // `istOffline`). Ein Umschalten würde den vorhandenen Bestand
        // wegwerfen und könnte den neuen nicht holen — der Reiter bliebe leer
        // zurück, ohne dass irgendetwas erreicht wäre. Deshalb hier gesperrt
        // statt im Modell eine zweite, ladefreie Umschaltung zu bauen.
        .disabled(istOffline)
    }

    /// Drei Fälle, die sich nicht vermischen dürfen — dieselbe Trennung, die
    /// `PhoneAlbumGridView.emptyState` und der `.fehler`-Zweig in
    /// `PhoneAlbumDetailView` schon vornehmen: Ein Netzfehler ist keine leere
    /// Mediathek, und ein laufender Erstabruf auch nicht.
    private static let offlineErklaerung =
        String(localized: "This tab loads directly from the server and keeps nothing offline. Albums kept offline are under Albums.")

    @ViewBuilder
    private var leerzustand: some View {
        if istOffline {
            ContentUnavailableView(
                "Offline",
                systemImage: "airplane",
                description: Text(Self.offlineErklaerung)
            )
        } else if let fehler = feed.fehler {
            ContentUnavailableView(
                "Photos Unavailable",
                systemImage: "wifi.slash",
                description: Text(fehler)
            )
            .overlay(alignment: .bottom) {
                Button("Try Again") {
                    Task { await feed.ladeVonVorne(apiClient: apiClient) }
                }
                .buttonStyle(.borderedProminent)
                .padding(.bottom, 40)
            }
        } else if feed.hatJeGeladen && !feed.laedt {
            // `!laedt` gehört dazu: `ladeVonVorne` leert die Liste **vor** dem
            // ersten `await`, und `hatJeGeladen` bleibt nach dem ersten Lauf
            // dauerhaft wahr. Ohne diese Bedingung stünde für die gesamte Dauer
            // jedes Aktualisieren-Zugs „Der Server kennt bisher keine Fotos" da
            // — im schnellen Netz ein Aufblitzen, im langsamen sekundenlang.
            //
            // Titel, Symbol und Text kommen vom Filter: „Keine Videos" ist
            // eine andere Auskunft als „Der Server kennt bisher keine Fotos",
            // und wer den Unterschied nicht liest, sucht den Fehler beim
            // Server statt beim Umschalter. Die drei Texte stehen in
            // ``PhoneFeedFilter`` und sind dort geprüft.
            ContentUnavailableView(
                feed.filter.leerTitel,
                systemImage: feed.filter.leerSymbol,
                description: Text(feed.filter.leerText)
            )
        } else {
            ContentUnavailableView {
                ProgressView()
            } description: {
                Text(feed.filter.ladeText)
            }
        }
    }
}
