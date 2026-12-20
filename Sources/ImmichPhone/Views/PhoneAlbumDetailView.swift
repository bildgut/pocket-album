import SwiftUI
import SwiftData

/// Ladezustand des Albumdetails. Assets als schmale Einträge — für das Raster
/// und die Navigation ins Einzelbild genügt das; EXIF, Name usw. lädt hier
/// niemand.
enum PhoneAlbumDetailState {
    case laedt
    case assets([PhoneAlbumGridEintrag])
    case leer
    case fehler(String)
}

/// Was eine Rasterkachel über ihr Asset wissen muss: die Kennung fürs
/// Thumbnail und fürs Einzelbild, und ob dort ein Video liegt — dann trägt die
/// Kachel ein Abzeichen mit der Laufzeit.
///
/// Bewusst kein `Asset`: Das Raster lud bisher nur IDs, und dabei bleibt es
/// weitgehend — EXIF, Name, Personen holt hier niemand. `isVideo` und
/// `duration` sind die zwei Felder, ohne die ein Video im Raster nicht von
/// einem Foto zu unterscheiden wäre.
///
/// `isFavorite` kam mit den Aktionen im Einzelbild dazu: Der Stern dort muss
/// beim Öffnen schon den richtigen Zustand zeigen, und die einzige Angabe, die
/// beide Wege (Albumdetail und Fotos-Reiter) ohnehin in der Hand haben, ist
/// die aus der Liste, die sie gebaut haben. Ein Nachschlagen je Einzelbild
/// wäre eine zusätzliche Serverabfrage für ein einzelnes Bit.
struct PhoneAlbumGridEintrag: Identifiable, Hashable {
    let id: String
    let isVideo: Bool
    /// Rohform des Servers (`"HH:MM:SS.mmm"`), gekürzt einmal vorab in `dauerKurz`.
    let duration: String?
    let dauerKurz: String?
    let isFavorite: Bool

    init(id: String, isVideo: Bool = false, duration: String? = nil, isFavorite: Bool = false) {
        self.id = id
        self.isVideo = isVideo
        self.duration = duration
        self.dauerKurz = isVideo ? VideoDuration.kurzform(duration) : nil
        self.isFavorite = isFavorite
    }

    init(asset: Asset) {
        self.init(
            id: asset.id,
            isVideo: asset.isVideo,
            duration: asset.duration,
            isFavorite: asset.isFavorite
        )
    }

    /// Derselbe Eintrag mit anderem Sternzustand — die Listen oben sind
    /// Wertetypen, ein Setzen von Hand an drei Stellen wäre drei Gelegenheiten,
    /// ein Feld zu vergessen.
    func mitFavorit(_ ist: Bool) -> PhoneAlbumGridEintrag {
        PhoneAlbumGridEintrag(id: id, isVideo: isVideo, duration: duration, isFavorite: ist)
    }
}

/// Albumdetail: dreispaltiges Raster quadratischer Thumbnails, Kopf mit Name,
/// Anzahl und Offline-Schaltfläche. Tippen auf eine Kachel öffnet
/// `PhoneAssetView` im Vollbild, gestartet an genau diesem Index.
///
/// **Laden:** online zuerst `getAlbumAssets` — liefert die volle, aktuelle
/// Reihenfolge. Schlägt das fehl, oder ist der Server laut `ConnectionManager`
/// ohnehin nicht erreichbar (`.offline`, siehe `PhoneRootView`s Weiche, die
/// diese Ansicht überhaupt erst erreichbar macht), fallen wir auf die in
/// `CachedAlbum.assetIds` vermerkten IDs zurück. Für das Raster reicht das:
/// Jede Kachel lädt ihr Thumbnail selbst (Nuke-Diskcache), das Einzelbild holt
/// sich sein Original bei Bedarf aus `LocalFileCacheManager` — siehe
/// `PhoneAssetView`.
struct PhoneAlbumDetailView: View {
    let album: Album
    var offline: PhoneOfflineModel

    @Environment(ConnectionManager.self) private var connection
    @Environment(PhoneViewerHost.self) private var viewerHost: PhoneViewerHost?
    @Environment(\.modelContext) private var modelContext

    @State private var state: PhoneAlbumDetailState = .laedt
    @State private var geladeneAssets: [String: Asset] = [:]
    @State private var scrollerSections: [PhoneDateScrollerSection] = []
    @State private var scrollerRevision = 0
    @State private var pinch = PhoneGridPinchModel()
    @State private var zoomSources = PhoneViewerZoomSources()
    @State private var scrollObserver = PhoneScrollObserver()
    @State private var prefetcher = PhoneGridPrefetcher()
    @State private var zeigtDiashow = false
    /// Gesetzt, solange das Blatt „Offline speichern“ offen ist.
    @State private var offlineBlattAlbum: Album?
    @State private var collageAuswahl = PhoneCollageAuswahl()
    @State private var collageAnfrage: PhoneCollageAnfrage?
    @State private var zeigtQuickPicker = false
    @State private var zeigtReiseImport = false

    @AppStorage(PhoneDateScrollerMetrics.showsDateScrollerKey, store: AppEnvironment.defaults)
    private var showsDateScroller = true

    private var badge: OfflineBadge { offline.badge(for: album.id) }

    /// Hielt der letzte Lauf dieses Albums vor einer Datei an, weil das Netz teuer
    /// ist und das Album nicht über Mobilfunk laden darf?
    private var wartetAufWLAN: Bool {
        OfflineSyncProgress.shared.wartetAufWLAN.contains(OfflinePin.pinId(kind: .album, targetId: album.id))
    }

    /// Der Text stand hier einmal als „Wartet auf WLAN oder auf den nächsten
    /// Durchgang" — und war an beiden Hälften falsch.
    ///
    /// Die zweite Hälfte versprach etwas, das es auf dem Telefon **nicht gibt**:
    /// `syncOfflineAlbums` wird hier ausschließlich durch das Antippen des
    /// Nutzers ausgelöst. Es gibt keinen `SyncEngine`, keinen Timer und keine
    /// Hintergrundaufgabe — das ist alles PR 2c und ungebaut. Ein Album, dessen
    /// einziger Lauf nicht durchkam, bliebe für immer stehen.
    ///
    /// Die erste Hälfte war unbelegbar: `OfflineDownloadManager.isMetered` ist
    /// `private`. Statt eine Ursache zu raten, sagt die Ansicht jetzt nur, was
    /// sie weiß — es fehlen noch Dateien — und bietet den einzigen Weg an, der
    /// auf diesem Gerät überhaupt existiert: es noch einmal anstoßen.
    ///
    /// Dass diese Meldung überhaupt so oft zu sehen war, lag an einer anderen
    /// Stelle: `isActive` wurde erst gesetzt, wenn die Dateiliste feststand,
    /// also nach dem Auflösen der Albumzugehörigkeit über die API. Für die
    /// Ansicht sah ein längst laufender Download aus wie gar keiner. Das ist in
    /// `OfflineDownloadManager` behoben; diese Meldung erscheint seither nur
    /// noch, wenn wirklich nichts läuft.
    private var zeigtUnvollstaendig: Bool {
        badge == .pending && !OfflineSyncProgress.shared.isActive
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if zeigtUnvollstaendig {
                        HStack(spacing: 8) {
                            // Immer eine Variable, nie ein Literal — SwiftUI parst
                            // Text-Literale als Markdown (siehe `PhoneAlbumTile`).
                            Text(wartetAufWLAN ? Self.wartetText : Self.unvollstaendigText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            // „Jetzt laden“ gibt nur **dieses** Album für Mobilfunk frei;
                            // „Erneut versuchen“ achtet weiter auf die Wahl jedes Albums.
                            Button(wartetAufWLAN ? Self.jetztLadenText : Self.erneutText) {
                                stosseLaufAn(mobilfunkFreigeben: wartetAufWLAN)
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    }
                    content(for: state)
                }
            }
            .scrollIndicators(showsDateScroller && !scrollerSections.isEmpty ? .hidden : .automatic)
            .onScrollGeometryChange(for: PhoneScrollMetrics.self) { geo in
                PhoneScrollMetrics(
                    offsetY: geo.contentOffset.y + geo.contentInsets.top,
                    viewportHeight: geo.containerSize.height,
                    width: geo.containerSize.width
                )
            } action: { _, newValue in
                if scrollObserver.metrics != newValue {
                    scrollObserver.metrics = newValue
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(PhoneViewerZoomSources.coordinateSpaceName)).minY
            } action: { minY in
                if scrollObserver.viewportMinY != minY {
                    scrollObserver.viewportMinY = minY
                }
            }
            .onScrollPhaseChange { _, newPhase in
                let scrolling = newPhase != .idle
                if scrollObserver.isScrolling != scrolling {
                    scrollObserver.isScrolling = scrolling
                }
            }
            .phoneGridPinch(pinch, scrollProxy: scrollProxy, zoomSources: zoomSources)
            .overlay {
                PhoneDateScrollerOverlay(
                    scrollObserver: scrollObserver,
                    sections: scrollerSections,
                    sectionsRevision: scrollerRevision,
                    columns: pinch.displayColumns,
                    headerHeightOverride: 0,
                    flows: true,
                    zoomSources: zoomSources,
                    hostBounds: viewerHost?.hostBounds ?? .zero,
                    onJump: { target in
                        scrollProxy.scrollTo(target.tileId, anchor: target.anchor)
                    }
                )
            }
        }
        .navigationTitle(PhoneAlbumSections.anzeigename(fuer: album))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(PhoneAlbumSections.anzeigename(fuer: album))
                        .font(.headline)
                        .lineLimit(1)
                    Text(assetCountText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                importButton
                diashowButton
                offlineButton
            }
        }
        .toolbar(collageAuswahl.istAktiv ? .hidden : .visible, for: .tabBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PhoneCollageOverlayPill(auswahl: collageAuswahl) {
                let inputs = bentoInputs(fuer: collageAuswahl.gewaehlteIds)
                collageAnfrage = PhoneCollageAnfrage(
                    photos: inputs,
                    albumTitle: PhoneAlbumSections.anzeigename(fuer: album)
                )
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: collageAuswahl.istAktiv)
        .fullScreenCover(isPresented: $zeigtDiashow) {
            PhoneDiashowView(eintraege: diashowEintraege, albumName: album.albumName)
        }
        .modifier(
            PhoneAlbumImportModifier(
                zeigtQuickPicker: $zeigtQuickPicker,
                zeigtReiseImport: $zeigtReiseImport,
                apiClient: connection.apiClient,
                album: album,
                onImportiert: { summary in
                    if summary.hatAenderungen {
                        Task { await load() }
                    }
                }
            )
        )
        .task(id: album.id) {
            await load()
        }
        .fullScreenCover(item: $collageAnfrage) { anfrage in
            if let apiClient = connection.apiClient {
                PhoneBentoCollageSheet(
                    photos: anfrage.photos,
                    albumTitle: anfrage.albumTitle,
                    apiClient: apiClient,
                    onDone: { collageAuswahl.beende() },
                    onPhotosChanged: { collageAuswahl.sync(ids: $0) }
                )
            }
        }
        .offlineBlatt(album: $offlineBlattAlbum, offline: offline)
        .onDisappear {
            prefetcher.stop()
        }
        // Wie in `PhoneAlbumGridView`: `syncOfflineAlbums` kann zurückkehren,
        // ohne `OfflineSyncProgress.isActive` je auf `true` zu setzen (getaktete
        // Verbindung, laufender Lauf, nichts zu laden). Ohne dieses `.onAppear`
        // bliebe das Abzeichen im Kopf hier auf dem letzten Stand beim Öffnen
        // dieser Ansicht stehen, auch wenn ein Lauf inzwischen still fertig wurde.
        .onAppear {
            offline.refresh(context: modelContext)
        }
    }

    @ViewBuilder
    private func content(for state: PhoneAlbumDetailState) -> some View {
        switch state {
        case .laedt:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        case .assets(let eintraege):
            grid(eintraege: eintraege)
        case .leer:
            // Befund aus der Prüfung dieser Nachbesserung: `.leer` deckt auch
            // den Offline-Fall ohne Cache ab (siehe `loadFromCache`) — dort hat
            // niemand geprüft, ob das Album wirklich leer ist, nur dass nichts
            // vorliegt. "Dieses Album ist leer" wäre dann eine unbelegte
            // Behauptung über den Server.
            ContentUnavailableView(
                "No Photos",
                systemImage: "photo.on.rectangle",
                description: Text(
                    connection.state.isOffline
                        ? String(localized: "No photos in the offline cache for this album.")
                        : String(localized: "This album is empty.")
                )
            )
            .padding(.top, 40)
        case .fehler(let meldung):
            ContentUnavailableView(
                "Album Unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text(meldung)
            )
            .padding(.top, 40)
        }
    }

    /// Die Liste, mit der die Diashow startet — genau die, die auch das Raster
    /// zeigt, in derselben Reihenfolge. Videos bleiben darin; sie auszulassen
    /// ist Sache von `PhoneDiashowFolge` (Begründung dort).
    private var diashowEintraege: [PhoneAlbumGridEintrag] {
        if case .assets(let eintraege) = state { return eintraege }
        return []
    }

    /// Startet die Diashow — für die Bildschirmsynchronisierung auf einen
    /// Apple TV, siehe `PhoneDiashowView`. Nur sichtbar, wenn überhaupt etwas
    /// geladen ist: Ein Knopf, der in eine schwarze Fläche führt, wäre
    /// schlechter als keiner.
    @ViewBuilder
    private var diashowButton: some View {
        if case .assets = state {
            Button {
                zeigtDiashow = true
            } label: {
                Label(Self.diashowLabel, systemImage: "play.rectangle")
            }
            .accessibilityLabel(Self.diashowLabel)
        }
    }

    private static let diashowLabel = String(localized: "Start Slideshow")

    private static let unvollstaendigText = String(localized: "Not fully downloaded yet.")
    private static let erneutText = String(localized: "Try Again")
    private static let wartetText = String(localized: "Waiting for Wi-Fi.")
    private static let jetztLadenText = String(localized: "Download Now")

    /// Der einzige Weg, einen Lauf auf dem Telefon nachzuholen. `force: true`
    /// überspringt das Wartefenster. Die Netzregel bleibt an: Früher lief dieser
    /// Anstoß mit `respectMetered: false` und lud damit **jedes** gepinnte Album
    /// über Mobilfunk, auch solche, deren Wahl „nur WLAN“ sagt — und blieb für den
    /// ganzen Lauf ohne Prüfung, auch wenn man unterwegs das WLAN verließ.
    /// `mobilfunkFreigeben` („Jetzt laden“) gibt nur dieses Album frei.
    private func stosseLaufAn(mobilfunkFreigeben: Bool) {
        guard let apiClient = connection.apiClient else { return }
        let container = modelContext.container
        let freigabe: Set<String> = mobilfunkFreigeben
            ? [OfflinePin.pinId(kind: .album, targetId: album.id)] : []
        Task.detached(priority: .userInitiated) {
            await OfflineDownloadManager.shared.syncOfflineAlbums(
                container: container,
                apiClient: apiClient,
                force: true,
                mobilfunkFreigabe: freigabe,
                ausloeser: mobilfunkFreigeben ? "Jetzt laden" : "Offline gewählt"
            )
        }
    }

    private var assetCountText: String {
        if case .assets(let eintraege) = state {
            return String(localized: "\(eintraege.count) photos")
        }
        return String(localized: "\(album.assetCount) photos")
    }

    /// Öffnet immer das Blatt „Offline speichern“ — auch wenn das Album schon
    /// offline liegt, damit Qualität/Mobilfunk geändert oder sicher mit
    /// Rückfrage entfernt werden können statt versehentlichem 1-Tap-Löschen.
    private var offlineButton: some View {
        Button {
            guard connection.apiClient != nil else { return }
            offlineBlattAlbum = album
        } label: {
            Label(
                badge.label,
                systemImage: badge == .cloud ? "arrow.down.circle" : badge.symbolName
            )
        }
        .disabled(connection.apiClient == nil)
        .accessibilityLabel(badge.label)
    }

    @ViewBuilder
    private var importButton: some View {
        let gate = ScopeActionGate(rechte: connection.keyRechte)
        if gate.canUploadAssets && gate.canAddToAlbum && connection.state.isConnected && connection.apiClient != nil {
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
                Label(String(localized: "Add from Apple Photos"), systemImage: "plus")
            }
            .accessibilityLabel(String(localized: "Add from Apple Photos"))
        }
    }

    @ViewBuilder
    private func grid(eintraege: [PhoneAlbumGridEintrag]) -> some View {
        let columns = PhoneRasterSpalten.gridItems(columns: pinch.displayColumns, spacing: 2)
        let apiClient = connection.apiClient
        let pipeline = connection.imagePipeline ?? .shared
        let connState = connection.state
        LazyVGrid(columns: columns, spacing: 2) {
            ForEach(Array(eintraege.enumerated()), id: \.element.id) { index, eintrag in
                let auswahlNummer = collageAuswahl.istAktiv ? collageAuswahl.nummer(fuer: eintrag.id) : nil
                PhoneGridTile(
                    eintrag: eintrag,
                    thumbnailURL: apiClient?.thumbnailURL(assetId: eintrag.id, size: .thumbnail),
                    pipeline: pipeline,
                    connectionState: connState
                )
                .opacity((collageAuswahl.istAktiv && eintrag.isVideo) ? 0.35 : 1.0)
                .overlay {
                    if collageAuswahl.istAktiv, auswahlNummer != nil {
                        Color.black.opacity(0.18)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if collageAuswahl.istAktiv && !eintrag.isVideo {
                        if let nummer = auswahlNummer {
                            let label = "\(nummer)"
                            Text(label)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(Marke.akzent, in: Circle())
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                                .padding(5)
                        } else {
                            Circle()
                                .stroke(.white.opacity(0.85), lineWidth: 1.5)
                                .background(Circle().fill(.black.opacity(0.18)))
                                .frame(width: 20, height: 20)
                                .padding(6)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if collageAuswahl.istAktiv {
                        guard !eintrag.isVideo else { return }
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            collageAuswahl.toggle(eintrag: eintrag)
                        }
                        PhoneCollageHaptik.auswahlGeaendert()
                    } else {
                        viewerHost?.open(
                            eintraege: eintraege,
                            startIndex: index,
                            zoomSources: zoomSources,
                            apiClient: apiClient,
                            pipeline: pipeline,
                            onGeloescht: { entferne(assetId: $0) },
                            onFavoritGeaendert: { setzeFavorit(assetId: $0, ist: $1) }
                        )
                    }
                }
                .onLongPressGesture(minimumDuration: 0.35) {
                    guard connection.apiClient != nil, !eintrag.isVideo else { return }
                    if !collageAuswahl.istAktiv {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            if collageAuswahl.starteMit(eintrag: eintrag) {
                                PhoneCollageHaptik.startAuswahl()
                            }
                        }
                    } else if collageAuswahl.waehleFallsNoetig(eintrag: eintrag) {
                        PhoneCollageHaptik.auswahlGeaendert()
                    }
                }
                .id(eintrag.id)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(PhoneGridTile.beschriftung(fuer: eintrag))
                .onAppear {
                    guard let apiClient, !connState.isOffline else { return }
                    prefetcher.prefetchAhead(
                        around: index,
                        entries: eintraege,
                        apiClient: apiClient,
                        pipeline: pipeline
                    )
                }
            }
        }
        .padding(.horizontal, 2)
        .animation(.smooth(duration: 0.22), value: pinch.displayColumns)
        .environment(zoomSources)
    }

    private func bentoInputs(fuer ids: [String]) -> [BentoPhotoInput] {
        let cachedAssets = OfflineDownloadManager.fetchCachedAssets(ids: ids, in: modelContext)
        let cachedById = Dictionary(cachedAssets.map { ($0.assetId, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.map { id in
            if let asset = geladeneAssets[id] {
                return BentoPhotoInput(asset: asset)
            }
            if let cached = cachedById[id] {
                return BentoPhotoInput(
                    id: id,
                    aspectRatio: BentoPhotoInput.normalizedAspectRatio(
                        width: cached.width,
                        height: cached.height,
                        orientation: nil
                    ),
                    city: cached.city,
                    state: cached.state,
                    country: cached.country,
                    localDateTime: nil,
                    fileCreatedAt: cached.fileCreatedAt
                )
            }
            return BentoPhotoInput(id: id)
        }
    }

    private func load() async {
        // `canBrowse` (die Voraussetzung, unter der `PhoneRootView` diese
        // Ansicht überhaupt zeigt) ist `isConnected || isOffline` — hier bleibt
        // also nur die Unterscheidung zwischen den beiden.
        guard let apiClient = connection.apiClient, connection.state.isConnected else {
            loadFromCache()
            return
        }
        do {
            let assets = try await apiClient.getAlbumAssets(albumId: album.id)
            geladeneAssets = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if assets.isEmpty {
                scrollerSections = []
                scrollerRevision &+= 1
                state = .leer
            } else {
                let prepared = await Task.detached(priority: .userInitiated) {
                    let eintraege = assets.map(PhoneAlbumGridEintrag.init(asset:))
                    let sections = PhoneDateScrollerMetrics.albumSections(
                        from: assets.map { (id: $0.id, dateString: $0.localDateTime ?? $0.fileCreatedAt) }
                    )
                    return (eintraege, sections)
                }.value
                guard !Task.isCancelled else { return }
                scrollerSections = prepared.1
                scrollerRevision &+= 1
                state = .assets(prepared.0)
            }
        } catch {
            loadFromCache(fehlermeldung: error.localizedDescription)
        }
    }

    private func loadFromCache(fehlermeldung: String? = nil) {
        let albumId = album.id
        let descriptor = FetchDescriptor<CachedAlbum>(
            predicate: #Predicate<CachedAlbum> { $0.albumId == albumId }
        )
        guard let cached = try? modelContext.fetch(descriptor).first, !cached.assetIds.isEmpty else {
            scrollerSections = []
            scrollerRevision &+= 1
            state = fehlermeldung.map { .fehler($0) } ?? .leer
            return
        }
        let geladen = eintraegeUndSektionen(fuer: cached.assetIds)
        scrollerSections = geladen.sections
        scrollerRevision &+= 1
        state = .assets(geladen.eintraege)
    }

    /// Offline-Pfad: `CachedAlbum` vermerkt nur die Reihenfolge der IDs, den
    /// Medientyp hält `CachedAsset`. Gebündeltes Nachschlagen in 500er-Paketen.
    private func eintraegeUndSektionen(
        fuer ids: [String]
    ) -> (eintraege: [PhoneAlbumGridEintrag], sections: [PhoneDateScrollerSection]) {
        let cachedAssets = OfflineDownloadManager.fetchCachedAssets(ids: ids, in: modelContext)
        let nachId = Dictionary(
            cachedAssets.map { ($0.assetId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let eintraege = ids.map { id in
            guard let cached = nachId[id] else { return PhoneAlbumGridEintrag(id: id) }
            return PhoneAlbumGridEintrag(
                id: id,
                isVideo: cached.type == AssetType.video.rawValue,
                duration: cached.duration,
                isFavorite: cached.isFavorite
            )
        }
        let sections = PhoneDateScrollerMetrics.albumSections(
            from: ids.map { id in (id: id, dateString: nachId[id]?.fileCreatedAt) }
        )
        return (eintraege, sections)
    }

    private func entferne(assetId: String) {
        guard case .assets(var liste) = state else { return }
        liste.removeAll { $0.id == assetId }
        scrollerSections = scrollerSections.compactMap { section in
            let remaining = section.assetIds.filter { $0 != assetId }
            guard !remaining.isEmpty else { return nil }
            return PhoneDateScrollerSection(id: section.id, bucket: section.bucket, assetIds: remaining)
        }
        scrollerRevision &+= 1
        // `.leer` statt einer leeren `.assets`-Liste, damit der Leerzustand
        // greift, den `content(for:)` ohnehin schon zeichnet.
        state = liste.isEmpty ? .leer : .assets(liste)
    }

    /// Hält den Sternzustand der Liste mit dem Einzelbild gleich — sonst zeigte
    /// ein zweites Öffnen desselben Fotos den alten Stand, bis `load()` wieder
    /// lief.
    private func setzeFavorit(assetId: String, ist: Bool) {
        guard case .assets(var liste) = state,
              let index = liste.firstIndex(where: { $0.id == assetId }) else { return }
        liste[index] = liste[index].mitFavorit(ist)
        state = .assets(liste)
    }
}

/// `Int` ist nicht `Identifiable` — `.fullScreenCover(item:)` braucht das aber,
/// um zwischen "kein Einzelbild offen" und "Index 0 offen" zu unterscheiden
/// (ein simples `Bool` + separater `@State var index` könnte beides
/// auseinanderlaufen lassen).
struct PhoneAssetStartIndex: Identifiable {
    let index: Int
    var id: Int { index }
}

private struct PhoneAlbumImportModifier: ViewModifier {
    @Binding var zeigtQuickPicker: Bool
    @Binding var zeigtReiseImport: Bool
    let apiClient: ImmichAPIClient?
    let album: Album
    let onImportiert: @MainActor (PhoneImportZusammenfassung) -> Void

    func body(content: Content) -> some View {
        if let apiClient {
            content
                .phoneQuickImport(
                    isPresented: $zeigtQuickPicker,
                    apiClient: apiClient,
                    targetAlbumId: album.id,
                    onAbgeschlossen: onImportiert
                )
                .sheet(isPresented: $zeigtReiseImport) {
                    PhoneAppleImportSheet(
                        apiClient: apiClient,
                        festesZielAlbum: album,
                        verfuegbareAlben: [],
                        kannInAlbumLegen: true,
                        onWechselZuManuell: {
                            zeigtReiseImport = false
                            zeigtQuickPicker = true
                        },
                        onImportiert: onImportiert
                    )
                }
        } else {
            content
        }
    }
}
