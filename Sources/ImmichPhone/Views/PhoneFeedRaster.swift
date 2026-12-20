import Nuke
import SwiftUI

/// Schlanker Viewport-Vorwärmer für Rasteransichten: hält die nächsten Thumbnails
/// in Scroll-Richtung vorab im Memory-Cache und drosselt Updates per Index-Schritt.
@MainActor
final class PhoneGridPrefetcher {
    private var prefetcher: ImagePrefetcher?
    private weak var boundPipeline: ImagePipeline?
    private var activeURLs: Set<URL> = []
    private var lastCenterIndex = -100

    func prefetchAhead(
        around index: Int,
        entries: [PhoneAlbumGridEintrag],
        apiClient: ImmichAPIClient,
        pipeline: ImagePipeline,
        lookahead: Int = 36,
        lookbehind: Int = 12
    ) {
        guard abs(index - lastCenterIndex) >= 6 || boundPipeline !== pipeline else { return }
        lastCenterIndex = index

        if boundPipeline !== pipeline {
            prefetcher?.stopPrefetching()
            let nextPrefetcher = ImagePrefetcher(
                pipeline: pipeline,
                destination: .memoryCache,
                maxConcurrentRequestCount: 4
            )
            nextPrefetcher.priority = .low
            prefetcher = nextPrefetcher
            boundPipeline = pipeline
            activeURLs.removeAll()
        }

        guard !entries.isEmpty else { return }
        let lower = max(0, index - lookbehind)
        let upper = min(entries.count - 1, index + lookahead)
        guard lower <= upper else { return }

        let targetURLs = (lower...upper).map { idx in
            apiClient.thumbnailURL(assetId: entries[idx].id, size: .thumbnail)
        }
        let targetSet = Set(targetURLs)
        let toStop = Array(activeURLs.subtracting(targetSet))
        let toStart = targetURLs.filter { !activeURLs.contains($0) }

        if !toStop.isEmpty {
            prefetcher?.stopPrefetching(with: toStop)
        }
        if !toStart.isEmpty {
            prefetcher?.startPrefetching(with: toStart)
        }
        activeURLs = targetSet
    }

    func stop() {
        prefetcher?.stopPrefetching()
        activeURLs.removeAll()
        lastCenterIndex = -100
    }
}

/// Das Tagesraster eines ``PhonePhotoFeed``: Kacheln, angeheftete
/// Tagesüberschriften, Nachladen, Rasterfuß und Einzelbild.
///
/// Aus `PhonePhotoFeedView` herausgelöst, damit der Orte-Reiter dasselbe Raster
/// zeigt, statt es nachzubauen. Gehört **in** ein `ScrollView`; Leerzustand,
/// Umschalter oder Filterleiste, Aktualisieren-Zug und `.task` bleiben bei der
/// aufrufenden Ansicht.
struct PhoneFeedRaster: View {

    var feed: PhonePhotoFeed
    let apiClient: ImmichAPIClient
    /// Offline fragt das Raster nicht nach — siehe `PhonePhotoFeedView.istOffline`.
    let istOffline: Bool
    var zoomSources: PhoneViewerZoomSources? = nil
    var auswahl: PhoneCollageAuswahl? = nil
    var onHeaderHeightMeasured: ((CGFloat) -> Void)? = nil

    @Environment(PhoneViewerHost.self) private var viewerHost: PhoneViewerHost?
    @Environment(ConnectionManager.self) private var connection: ConnectionManager?
    @Environment(PhoneGridPinchModel.self) private var envPinch: PhoneGridPinchModel?

    @State private var localPinch = PhoneGridPinchModel()
    @State private var localZoomSources = PhoneViewerZoomSources()
    @State private var prefetcher = PhoneGridPrefetcher()

    private var activePinch: PhoneGridPinchModel {
        envPinch ?? localPinch
    }

    private var activeZoomSources: PhoneViewerZoomSources {
        zoomSources ?? localZoomSources
    }

    var body: some View {
        let columns = PhoneRasterSpalten.gridItems(columns: activePinch.displayColumns, spacing: 2)
        let firstSectionId = feed.abschnitte.first?.id
        let pipeline = connection?.imagePipeline ?? .shared
        let connState = connection?.state ?? .disconnected

        let gridContent = VStack {
            // `pinnedViews`, damit die Tagesüberschrift beim Scrollen stehen
            // bleibt, solange ihr Tag läuft.
            LazyVGrid(columns: columns, spacing: 2, pinnedViews: [.sectionHeaders]) {
                ForEach(feed.abschnitte) { abschnitt in
                    Section {
                        ForEach(abschnitt.kacheln) { kachel in
                            kachelButton(kachel, pipeline: pipeline, connectionState: connState)
                                .id(kachel.id)
                        }
                    } header: {
                        tagesUeberschrift(abschnitt.titel, measureHeight: abschnitt.id == firstSectionId)
                    }
                }
            }
            .padding(.horizontal, 2)
            .animation(.smooth(duration: 0.22), value: activePinch.displayColumns)
            .environment(activeZoomSources)

            fuss
        }
        .onDisappear {
            prefetcher.stop()
        }

        if envPinch == nil {
            gridContent
                .phoneGridPinch(localPinch, zoomSources: activeZoomSources)
        } else {
            gridContent
        }
    }

    private func kachelButton(
        _ kachel: PhoneFeedKachel,
        pipeline: ImagePipeline,
        connectionState: ConnectionState
    ) -> some View {
        let auswahlNummer = auswahl?.istAktiv == true ? auswahl?.nummer(fuer: kachel.eintrag.id) : nil
        return PhoneGridTile(
            eintrag: kachel.eintrag,
            thumbnailURL: apiClient.thumbnailURL(assetId: kachel.eintrag.id, size: .thumbnail),
            pipeline: pipeline,
            connectionState: connectionState
        )
        .opacity((auswahl?.istAktiv == true && kachel.eintrag.isVideo) ? 0.35 : 1.0)
        .overlay {
            if auswahl?.istAktiv == true, auswahlNummer != nil {
                Color.black.opacity(0.18)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let auswahl, auswahl.istAktiv, !kachel.eintrag.isVideo {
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
            if let auswahl, auswahl.istAktiv {
                guard !kachel.eintrag.isVideo else { return }
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    auswahl.toggle(eintrag: kachel.eintrag)
                }
                PhoneCollageHaptik.auswahlGeaendert()
            } else {
                viewerHost?.open(
                    eintraege: feed.eintraege,
                    startIndex: kachel.flachIndex,
                    zoomSources: activeZoomSources,
                    apiClient: apiClient,
                    pipeline: pipeline,
                    onGeloescht: { id in Task { await feed.entferne(assetId: id) } }
                    // Kein `onFavoritGeaendert`: Der Stern läuft über
                    // ``PhoneFavoritMeldung`` und erreicht so **jeden** Feed.
                )
            }
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            guard let auswahl, !kachel.eintrag.isVideo else { return }
            if !auswahl.istAktiv {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    if auswahl.starteMit(eintrag: kachel.eintrag) {
                        PhoneCollageHaptik.startAuswahl()
                    }
                }
            } else if auswahl.waehleFallsNoetig(eintrag: kachel.eintrag) {
                PhoneCollageHaptik.auswahlGeaendert()
            }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(PhoneGridTile.beschriftung(fuer: kachel.eintrag))
        .onAppear {
            if !istOffline {
                prefetcher.prefetchAhead(
                    around: kachel.flachIndex,
                    entries: feed.eintraege,
                    apiClient: apiClient,
                    pipeline: pipeline
                )
            }
            guard kachel.flachIndex >= feed.eintraege.count - PhonePhotoFeed.nachladeSchwelle else { return }
            Task {
                guard !istOffline else { return }
                await feed.ladeWeitere(apiClient: apiClient)
            }
        }
    }

    /// Immer eine Variable, nie ein `Text`-Literal — SwiftUI parst Literale als
    /// Markdown (siehe `PhoneAlbumTile`).
    @ViewBuilder
    private func tagesUeberschrift(_ titel: String, measureHeight: Bool) -> some View {
        let label = HStack {
            Text(verbatim: titel)
                .font(.subheadline.weight(.semibold))
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)

        if measureHeight, let onHeaderHeightMeasured {
            label.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                if height > 0 {
                    onHeaderHeightMeasured(height)
                }
            }
        } else {
            label
        }
    }

    static func dateScrollerSections(from abschnitte: [PhoneFeedAbschnitt]) -> [PhoneDateScrollerSection] {
        abschnitte.map { abschnitt in
            PhoneDateScrollerSection(
                id: abschnitt.id,
                bucket: abschnitt.id,
                assetIds: abschnitt.kacheln.map(\.eintrag.id)
            )
        }
    }

    /// Spinner, solange noch etwas kommt — oder die Fehlermeldung samt
    /// Wiederholung. Ein stiller Abbruch sähe sonst aus wie „mehr gibt es nicht".
    @ViewBuilder
    private var fuss: some View {
        if let fehler = feed.fehler, !feed.eintraege.isEmpty {
            VStack(spacing: 8) {
                Text(fehler)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try Again") {
                    Task {
                        guard !istOffline else { return }
                        await feed.ladeWeitere(apiClient: apiClient)
                    }
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        } else if feed.laedt && !feed.eintraege.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(24)
        }
    }
}

/// Gemeinsamer `ScrollView`-Mantel für ``PhonePhotoFeedView`` und ``PhoneFavoritenView``
/// mit dynamischem Spalten-Pinch, Liquid-Glass ``PhoneDateScroller`` und isoliertem
/// ``PhoneViewerZoomSources`` je Ansicht.
struct PhoneFeedScrollContainer<EmptyOverlay: View>: View {
    var feed: PhonePhotoFeed
    let apiClient: ImmichAPIClient
    let istOffline: Bool
    var auswahl: PhoneCollageAuswahl? = nil
    @ViewBuilder var emptyOverlay: () -> EmptyOverlay

    @Environment(PhoneViewerHost.self) private var viewerHost: PhoneViewerHost?
    @AppStorage(PhoneDateScrollerMetrics.showsDateScrollerKey, store: AppEnvironment.defaults)
    private var showsDateScroller = true
    @State private var pinch = PhoneGridPinchModel()
    @State private var zoomSources = PhoneViewerZoomSources()
    @State private var scrollObserver = PhoneScrollObserver()

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                PhoneFeedRaster(
                    feed: feed,
                    apiClient: apiClient,
                    istOffline: istOffline,
                    zoomSources: zoomSources,
                    auswahl: auswahl,
                    onHeaderHeightMeasured: { height in
                        if abs(scrollObserver.dayHeaderHeight - height) > 0.5 {
                            scrollObserver.dayHeaderHeight = height
                        }
                    }
                )
            }
            .scrollIndicators(showsDateScroller && !feed.scrollerSections.isEmpty ? .hidden : .automatic)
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
                    sections: feed.scrollerSections,
                    sectionsRevision: feed.scrollerRevision,
                    columns: pinch.displayColumns,
                    flows: false,
                    zoomSources: zoomSources,
                    hostBounds: viewerHost?.hostBounds ?? .zero,
                    onJump: { target in
                        scrollProxy.scrollTo(target.tileId, anchor: target.anchor)
                    }
                )
            }
            .overlay {
                if feed.abschnitte.isEmpty {
                    emptyOverlay()
                }
            }
        }
        .environment(pinch)
        .environment(zoomSources)
    }
}
