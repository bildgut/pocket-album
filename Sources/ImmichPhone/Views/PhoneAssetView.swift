import ImageIO
import Nuke
import SwiftData
import SwiftUI
import UIKit

/// Reine Mathematik für Drag-Down-Dismiss (`PageDismissPull`) und Pinch-Out-Dismiss (`< 0,8×`).
enum PageDismissPull {
    static let minDragScale: CGFloat = 0.65
    static let pinchCloseScale: CGFloat = 0.8

    /// Verkleinert das Bild beim Nach-unten-Ziehen stufenlos von 1,0× bis auf 0,65×.
    static func dragScale(for translation: CGSize, containerHeight: CGFloat) -> CGFloat {
        1 - 0.35 * min(1, max(0, translation.height) / max(containerHeight * 0.5, 1))
    }

    /// Steuert das Hintergrund-Alpha bei Drag-Down oder Pinch-Out (< 1,0×).
    static func backdropOpacity(drag: CGSize?, pinchScale: CGFloat?, containerHeight: CGFloat) -> Double {
        let dragAlpha = drag.map {
            Double(1 - min(1, max(0, $0.height) / max(containerHeight * 0.35, 1)))
        } ?? 1
        let pinchAlpha = pinchScale.map {
            Double(min(1, max(0, ($0 - 0.5) / 0.5)))
        } ?? 1
        return min(dragAlpha, pinchAlpha)
    }

    /// Drag-Down darf auf gezoomten Fotos (`scale > 1`) oder während des Video-Scrubbings nicht abfangen.
    static func shouldStartPull(translation: CGSize, isZoomed: Bool, isScrubbing: Bool) -> Bool {
        guard !isZoomed, !isScrubbing else { return false }
        return translation.height > 10 && abs(translation.height) > abs(translation.width) * 1.25
    }

    static func shouldDismissOnDragEnd(translation: CGSize, velocity: CGSize) -> Bool {
        (translation.height > 90 && velocity.height > -200) || velocity.height > 600
    }

    static func shouldDismissOnPinchEnd(scale: CGFloat) -> Bool {
        scale < pinchCloseScale
    }

    static func clampedPinchCloseScale(_ scale: CGFloat) -> CGFloat {
        min(1.0, max(0.5, scale))
    }
}

/// Einzelbildansicht mit Wischnavigation (`TabView(.page)`), Live Photos (`PhoneLivePhotoOverlay`),
/// zoombarem `AVPlayerLayer`-Video (`PhoneVideoPlayer` + `PhoneVideoBar`), Pull/Pinch-Dismiss
/// sowie Promise-basiertem Teilen (`PhonePromiseShare`).
struct PhoneAssetView: View {
    let eintraege: [PhoneAlbumGridEintrag]
    let start: Int
    /// Meldet der Elternansicht, dass dieses Asset im Papierkorb liegt, damit sie es aus ihrer Liste nimmt.
    let onGeloescht: (String) -> Void
    /// Meldet den neuen Sternzustand nach oben, damit ein zweites Öffnen desselben Fotos den aktuellen Stand zeigt.
    let onFavoritGeaendert: (String, Bool) -> Void
    /// Optionaler Host-Callback zum Schließen (z. B. `PhoneViewerHost`); `nil` fällt auf `dismiss()` zurück.
    var onRequestDismiss: (() -> Void)? = nil
    /// Optionaler Callback bei jedem Asset-/Seitenwechsel, damit `PhoneViewerHost` zur aktuellen Kachel zurückfliegt.
    var onCurrentAssetChanged: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion

    @State private var aktuelleId: String?
    @State private var seiten: [PhoneAlbumGridEintrag]
    @State private var favoritenAenderungen: [String: Bool] = [:]
    @State private var zeigtLoeschfrage = false
    @State private var laufendeAktion: PhoneEinzelbildAktion?
    @State private var fehlermeldung: String?
    @State private var promiseShareRequest: PhonePromiseShareRequest?
    @State private var sharedLinkAction: PhoneSharedLinkAction?
    @State private var zeigtInfo = false

    // Chrome, Dismiss-Pull & Pinch-Out
    @State private var zeigtSteuerung = true
    @State private var closeDrag: CGSize?
    @State private var closePinch: CGFloat?
    @State private var isCurrentPageZoomed = false
    @State private var hatSeitOeffnenGewechselt = false
    private let initialesAssetId: String?

    // Live Photos & Metadaten-Cache
    @State private var liveVideoIDs: [String: String] = [:]
    @State private var metainfos: [String: PhoneViewerAssetMeta] = [:]
    @State private var liveRegistry = PhoneLivePhotoRegistry()
    @State private var livePrefetcher = PhoneLivePhotoPrefetcher()
    @State private var detailTask: Task<Void, Never>?

    // Gemeinsamer Video-Wiedergabe-Controller
    @State private var videoPlayback = PhoneVideoPlayback()
    @State private var chromeFadeTask: Task<Void, Never>?

    @AppStorage(PhoneLivePhotoController.stillDefaultsKey, store: AppEnvironment.defaults)
    private var livePhotosStill = false

    @AppStorage(HDRImageDecoder.enabledKey, store: AppEnvironment.defaults)
    private var showHDR = true

    @State private var hdrAssetIds: Set<String> = []
    @State private var sdrPreviewActive = false

    init(
        eintraege: [PhoneAlbumGridEintrag],
        start: Int,
        onGeloescht: @escaping (String) -> Void = { _ in },
        onFavoritGeaendert: @escaping (String, Bool) -> Void = { _, _ in },
        onRequestDismiss: (() -> Void)? = nil,
        onCurrentAssetChanged: ((String) -> Void)? = nil
    ) {
        self.eintraege = eintraege
        self.start = start
        self.onGeloescht = onGeloescht
        self.onFavoritGeaendert = onFavoritGeaendert
        self.onRequestDismiss = onRequestDismiss
        self.onCurrentAssetChanged = onCurrentAssetChanged
        let initialId = eintraege.indices.contains(start) ? eintraege[start].id : nil
        self.initialesAssetId = initialId
        _aktuelleId = State(initialValue: initialId)
        _seiten = State(initialValue: eintraege)
    }

    private var pageSelectionBinding: Binding<String?> {
        Binding(
            get: { aktuelleId },
            set: { newId in
                if let newId, newId != aktuelleId {
                    hatSeitOeffnenGewechselt = true
                }
                aktuelleId = newId
            }
        )
    }

    private var aktuellerEintrag: PhoneAlbumGridEintrag? {
        guard let aktuelleId else { return nil }
        return seiten.first { $0.id == aktuelleId }
    }

    private var aktuellerIndex: Int? {
        guard let aktuelleId else { return nil }
        return seiten.firstIndex { $0.id == aktuelleId }
    }

    private func viewerSpecBadges(for eintrag: PhoneAlbumGridEintrag) -> [MediaSpecBadge] {
        guard let meta = metainfos[eintrag.id] else { return [] }
        return MediaSpecExtractor.badges(
            fileName: meta.originalFileName ?? "",
            isVideo: eintrag.isVideo,
            isLivePhoto: false,
            isHDR: false,
            width: meta.width,
            height: meta.height,
            includeStandardFormats: false
        )
    }

    private var activeLiveController: PhoneLivePhotoController? {
        guard let aktuelleId else { return nil }
        return liveRegistry.controller(for: aktuelleId)
    }

    private func istFavorit(_ eintrag: PhoneAlbumGridEintrag) -> Bool {
        favoritenAenderungen[eintrag.id] ?? eintrag.isFavorite
    }

    private var serverVerfuegbar: Bool {
        connection.apiClient != nil && !connection.state.isOffline
    }

    private var arbeitet: Bool { laufendeAktion != nil }

    private var hatSchreibknoepfe: Bool {
        connection.keyRechte.darf(KeyRechte.favorit) || connection.keyRechte.darf(KeyRechte.loeschen)
    }

    private var showsChrome: Bool {
        zeigtSteuerung && closeDrag == nil && closePinch == nil
    }

    private func meldeFehler(_ error: Error, recht: String) {
        if case APIError.httpError(403) = error {
            connection.merkeAbgelehnt(recht)
            fehlermeldung = Self.rechtFehltText
        } else {
            fehlermeldung = error.localizedDescription
        }
    }

    private var showsTopActionButtons: Bool {
        aktuellerEintrag?.isVideo == true && videoPlayback.itemID != nil
    }

    var body: some View {
        GeometryReader { proxy in
            let height = max(proxy.size.height, 1)
            let bottomInset = proxy.safeAreaInsets.bottom
            let backdropAlpha = PageDismissPull.backdropOpacity(
                drag: closeDrag,
                pinchScale: closePinch,
                containerHeight: height
            )
            let dragScale = closeDrag.map {
                PageDismissPull.dragScale(for: $0, containerHeight: height)
            } ?? 1.0

            ZStack {
                Color.black
                    .opacity(backdropAlpha)
                    .ignoresSafeArea()

                TabView(selection: pageSelectionBinding) {
                    ForEach(seiten) { eintrag in
                        let meta = metainfos[eintrag.id]
                        let liveVideoId = resolvedLiveVideoId(for: eintrag.id)
                        PhoneAssetPage(
                            eintrag: eintrag,
                            isCurrentPage: eintrag.id == aktuelleId,
                            isStepArrival: hatSeitOeffnenGewechselt || (initialesAssetId != nil && eintrag.id != initialesAssetId),
                            livePhotoVideoId: liveVideoId,
                            meta: meta,
                            videoPlayback: videoPlayback,
                            showsVideoControls: showsChrome,
                            bottomSafeAreaInset: bottomInset,
                            liveRegistry: liveRegistry,
                            prefersHDR: showHDR && !sdrPreviewActive,
                            onHDRDetected: { id, isHDR in
                                if isHDR {
                                    hdrAssetIds.insert(id)
                                } else {
                                    hdrAssetIds.remove(id)
                                }
                            },
                            onToggleChrome: { toggleChrome() },
                            onVideoPlayed: { scheduleChromeFadeForVideo() },
                            onZoomChanged: { zoomed in
                                if eintrag.id == aktuelleId {
                                    isCurrentPageZoomed = zoomed
                                }
                            },
                            onPinchCloseChanged: { scale in
                                handlePinchCloseChanged(scale)
                            },
                            onPinchCloseEnded: { scale in
                                handlePinchCloseEnded(scale)
                            },
                            onDismissDragChanged: { moved in
                                handleDismissDragChanged(moved)
                            },
                            onDismissDragEnded: { moved, vel in
                                handleDismissDragEnded(moved, velocity: vel)
                            }
                        )
                        .tag(Optional(eintrag.id))
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
                .scaleEffect(dragScale)
                .offset(closeDrag ?? .zero)
                .onChange(of: Self.entriesFingerprint(eintraege)) {
                    seiten = PhoneEinzelbildSeiten.abgleich(alt: seiten, neu: eintraege, aktuell: aktuelleId)
                }
            }
            .overlay(alignment: .top) {
                if showsChrome {
                    VStack(spacing: 8) {
                        HStack(alignment: .center, spacing: 6) {
                            if let eintrag = aktuellerEintrag,
                               !eintrag.isVideo,
                               let liveController = activeLiveController,
                               liveController.isLivePhoto {
                                PhoneLivePhotoBadge(controller: liveController)
                            }

                            if let eintrag = aktuellerEintrag {
                                if !eintrag.isVideo && showHDR && hdrAssetIds.contains(eintrag.id) {
                                    Button {
                                        sdrPreviewActive.toggle()
                                    } label: {
                                        MediaSpecBadgePill(
                                            label: sdrPreviewActive ? "SDR" : "HDR",
                                            style: sdrPreviewActive ? .outlined : .accentGold,
                                            compact: true,
                                            onDarkBackdrop: true
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .sensoryFeedback(.selection, trigger: sdrPreviewActive)
                                    .accessibilityLabel(String(localized: "HDR / SDR comparison"))
                                    .accessibilityValue(sdrPreviewActive ? "SDR" : "HDR")
                                    .accessibilityHint(String(localized: "Double tap to toggle HDR display for this photo."))
                                }

                                let badges = viewerSpecBadges(for: eintrag)
                                ForEach(badges) { badge in
                                    MediaSpecBadgePill(badge: badge, compact: true, onDarkBackdrop: true)
                                }
                            }

                            Spacer(minLength: 8)

                            if showsTopActionButtons, let eintrag = aktuellerEintrag {
                                aktionsKapsel(eintrag: eintrag)
                            }

                            schliessenKnopf
                        }

                        if showsTopActionButtons && !serverVerfuegbar && aktuellerEintrag != nil && hatSchreibknoepfe {
                            HStack {
                                Spacer()
                                offlineHinweisKapsel
                            }
                        }

                        if let notice = activeLiveController?.liveNotice {
                            PhoneLivePhotoNoticeView(notice: notice) { dismissed in
                                withAnimation(.easeIn(duration: 0.25)) {
                                    activeLiveController?.dismissNotice(dismissed)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.opacity)
                    .accessibilityElement(children: .contain)
                }
            }
            .overlay(alignment: .bottom) {
                if showsChrome, !showsTopActionButtons, let eintrag = aktuellerEintrag {
                    VStack(spacing: 10) {
                        if !serverVerfuegbar && hatSchreibknoepfe {
                            offlineHinweisKapsel
                        }
                        aktionsKapsel(eintrag: eintrag)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.opacity)
                    .accessibilityElement(children: .contain)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            videoPlayback.ended = {
                chromeFadeTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) {
                    zeigtSteuerung = true
                }
            }
            if let aktuelleId {
                onCurrentAssetChanged?(aktuelleId)
            }
            aktualisiereUmgebung()
        }
        .onDisappear {
            bereinigeAlleRessourcen()
        }
        .onChange(of: aktuelleId) { oldId, newId in
            if oldId != nil, newId != oldId {
                hatSeitOeffnenGewechselt = true
            }
            isCurrentPageZoomed = false
            sdrPreviewActive = false
            closeDrag = nil
            closePinch = nil
            chromeFadeTask?.cancel()
            if let newId {
                onCurrentAssetChanged?(newId)
            }
            aktualisiereUmgebung()
        }
        .onChange(of: livePhotosStill) {
            aktualisiereLivePrefetch()
        }
        .onChange(of: envReduceMotion) {
            aktualisiereLivePrefetch()
        }
        // `.alert`, NIEMALS `.confirmationDialog` (CLAUDE.md / iOS 26).
        .alert(Self.loeschTitel, isPresented: $zeigtLoeschfrage) {
            Button(Self.abbrechenText, role: .cancel) { }
            Button(Self.loeschBestaetigenText, role: .destructive) { loesche() }
        } message: {
            Text(Self.loeschErklaerung)
        }
        .alert(
            Self.fehlerTitel,
            isPresented: Binding(get: { fehlermeldung != nil }, set: { if !$0 { fehlermeldung = nil } })
        ) {
            Button(Self.okText, role: .cancel) { fehlermeldung = nil }
        } message: {
            Text(verbatim: fehlermeldung ?? "")
        }
        .promiseShareSheet(item: $promiseShareRequest, fromTop: true)
        .sheet(item: $sharedLinkAction) { action in
            if let apiClient = connection.apiClient {
                PhoneSharedLinkSheet(action: action, apiClient: apiClient)
            }
        }
        .sheet(isPresented: $zeigtInfo) {
            if let aktuelleId {
                PhoneAssetInfoSheet(assetId: aktuelleId)
            }
        }
    }

    // MARK: - Drag-Down- & Pinch-Out-Dismiss

    /// Allokationsfreier Struktur-Fingerabdruck (erkennt Hinzufügen, Löschen und Umordnen,
    /// ohne bei jedem `body`-Durchlauf ein komplettes `[String]`-Array anzulegen).
    private static func entriesFingerprint(_ eintraege: [PhoneAlbumGridEintrag]) -> Int {
        var hasher = Hasher()
        hasher.combine(eintraege.count)
        for eintrag in eintraege {
            hasher.combine(eintrag.id)
        }
        return hasher.finalize()
    }

    private func handleDismissDragChanged(_ translation: CGSize) {
        guard !isCurrentPageZoomed, !videoPlayback.isScrubbing else { return }
        if closeDrag == nil {
            activeLiveController?.stopAll(settling: 0)
        }
        closeDrag = CGSize(
            width: translation.width,
            height: max(0, translation.height)
        )
    }

    private func handleDismissDragEnded(_ translation: CGSize, velocity: CGSize) {
        guard closeDrag != nil else { return }
        if PageDismissPull.shouldDismissOnDragEnd(translation: translation, velocity: velocity) {
            closeDrag = CGSize(width: translation.width, height: max(0, translation.height))
            schliesseEinzelbild()
        } else {
            withAnimation(.spring(duration: 0.3, bounce: 0.15)) {
                closeDrag = nil
            }
        }
    }

    private func handlePinchCloseChanged(_ scale: CGFloat?) {
        if let scale {
            let clamped = PageDismissPull.clampedPinchCloseScale(scale)
            if closePinch == nil {
                activeLiveController?.stopAll(settling: 0)
            }
            closePinch = clamped
        } else {
            if closePinch != nil {
                withAnimation(.easeOut(duration: 0.2)) {
                    closePinch = nil
                }
            }
        }
    }

    private func handlePinchCloseEnded(_ scale: CGFloat) -> Bool {
        if PageDismissPull.shouldDismissOnPinchEnd(scale: scale) {
            closePinch = PageDismissPull.clampedPinchCloseScale(scale)
            schliesseEinzelbild()
            return true
        }
        withAnimation(.easeOut(duration: 0.25)) {
            closePinch = nil
        }
        return false
    }

    private func toggleChrome() {
        chromeFadeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            zeigtSteuerung.toggle()
        }
    }

    private func scheduleChromeFadeForVideo() {
        chromeFadeTask?.cancel()
        chromeFadeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled,
                  videoPlayback.isPlaying,
                  !videoPlayback.isScrubbing,
                  zeigtSteuerung else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                zeigtSteuerung = false
            }
        }
    }

    private func schliesseEinzelbild() {
        bereinigeAlleRessourcen()
        if let onRequestDismiss {
            onRequestDismiss()
        } else {
            dismiss()
        }
    }

    private func bereinigeAlleRessourcen() {
        chromeFadeTask?.cancel()
        chromeFadeTask = nil
        detailTask?.cancel()
        detailTask = nil
        livePrefetcher.cancelAll()
        liveRegistry.releaseAll()
        videoPlayback.end()
    }

    // MARK: - Metadaten & Nachbar-Prefetch (index ± 1)

    private func resolvedLiveVideoId(for assetId: String) -> String? {
        guard let raw = liveVideoIDs[assetId], !raw.isEmpty else { return nil }
        return raw
    }

    private func aktualisiereUmgebung() {
        detailTask?.cancel()
        guard let index = aktuellerIndex else { return }
        let targetIndices = [index, index + 1, index - 1].filter { seiten.indices.contains($0) }
        let entriesToCheck = targetIndices.map { seiten[$0] }

        // 1. Sofortigen lokalen Cache (`CachedAsset`) gebündelt in einem SwiftData-Fetch auslesen.
        let uncachedIds = entriesToCheck.map(\.id).filter { metainfos[$0] == nil }
        if !uncachedIds.isEmpty {
            for cached in OfflineDownloadManager.fetchCachedAssets(ids: uncachedIds, in: modelContext) {
                metainfos[cached.assetId] = PhoneViewerAssetMeta(cached: cached)
                if let videoId = cached.livePhotoVideoId, !videoId.isEmpty {
                    liveVideoIDs[cached.assetId] = videoId
                }
            }
        }
        aktualisiereLivePrefetch()

        // 2. Falls online, fehlende Server-Details für aktuell + Nachbarn (`index ± 1`) parallel laden.
        guard let apiClient = connection.apiClient, !connection.state.isOffline else { return }
        let missing = entriesToCheck.filter { liveVideoIDs[$0.id] == nil || metainfos[$0.id]?.fromServer != true }
        guard !missing.isEmpty else { return }

        let missingIds = missing.map(\.id)
        detailTask = Task { @MainActor in
            await withTaskGroup(of: (String, Asset?).self) { group in
                for id in missingIds {
                    group.addTask {
                        let asset = try? await apiClient.getAssetDetail(id: id)
                        return (id, asset)
                    }
                }
                for await (id, asset) in group {
                    guard !Task.isCancelled else { return }
                    if let asset {
                        metainfos[id] = PhoneViewerAssetMeta(
                            asset: asset,
                            localFilePath: metainfos[id]?.localFilePath,
                            fromServer: true
                        )
                        liveVideoIDs[id] = asset.livePhotoVideoId ?? ""
                    } else if liveVideoIDs[id] == nil {
                        liveVideoIDs[id] = ""
                    }
                }
            }
            guard !Task.isCancelled else { return }
            aktualisiereLivePrefetch()
        }
    }

    private func aktualisiereLivePrefetch() {
        guard let index = aktuellerIndex else {
            livePrefetcher.cancelAll()
            return
        }
        let autoEnabled = !livePhotosStill && !envReduceMotion && !UIAccessibility.isReduceMotionEnabled
        guard autoEnabled, let apiClient = connection.apiClient, !connection.state.isOffline else {
            livePrefetcher.cancelAll()
            return
        }
        let targetIDs = PhoneLivePhotoController.neighborVideoIDs(
            around: index,
            entries: seiten,
            videoIDByAssetID: liveVideoIDs
        )
        livePrefetcher.prefetch(videoIDs: targetIDs, apiClient: apiClient)
    }

    // MARK: - Aktionsleiste

    private var schliessenKnopf: some View {
        Button {
            schliesseEinzelbild()
        } label: {
            Image(systemName: "xmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.schliessenText)
    }

    private var offlineHinweisKapsel: some View {
        Text(verbatim: Self.offlineHinweis)
            .font(.caption2)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: .capsule)
    }

    private func aktionsKapsel(eintrag: PhoneAlbumGridEintrag) -> some View {
        HStack(spacing: 4) {
            leistenknopf(
                symbol: "square.and.arrow.up",
                beschriftung: Self.teilenText,
                aktion: .teilen
            ) {
                teile(eintrag)
            }
            if connection.keyRechte.darf(KeyRechte.favorit) {
                leistenknopf(
                    symbol: istFavorit(eintrag) ? "star.fill" : "star",
                    beschriftung: istFavorit(eintrag) ? Self.favoritEntfernenText : Self.favoritSetzenText,
                    aktion: .favorit,
                    farbe: istFavorit(eintrag) ? Theme.favorite : .white,
                    aktiv: serverVerfuegbar
                ) {
                    schalteFavorit(eintrag)
                }
            }
            leistenknopf(
                symbol: "info.circle",
                beschriftung: Self.infoText,
                aktion: .info
            ) {
                zeigtInfo = true
            }
            if connection.keyRechte.darf(KeyRechte.loeschen) {
                leistenknopf(
                    symbol: "trash",
                    beschriftung: Self.loeschenText,
                    aktion: .loeschen,
                    aktiv: serverVerfuegbar
                ) {
                    zeigtLoeschfrage = true
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 48)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func leistenknopf(
        symbol: String,
        beschriftung: String,
        aktion: PhoneEinzelbildAktion,
        farbe: Color = .white,
        aktiv: Bool = true,
        tippen: @escaping () -> Void
    ) -> some View {
        Button(action: tippen) {
            Group {
                if laufendeAktion == aktion {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: symbol)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(aktiv ? farbe : Color.white.opacity(0.35))
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!aktiv || arbeitet)
        .accessibilityLabel(beschriftung)
    }

    // MARK: - Promise-basiertes Teilen (0 Bytes Vorab-Download)

    @MainActor
    private func teile(_ eintrag: PhoneAlbumGridEintrag) {
        guard !arbeitet else { return }
        let id = eintrag.id
        let lokal = PhoneOriginaldatei.aufPlatte(assetId: id, context: modelContext)
        let meta = metainfos[id]

        let weg = PhoneTeilenWeg.bestimme(lokal: lokal, hatServer: serverVerfuegbar)
        if case .nichts = weg, meta?.localFilePath == nil {
            fehlermeldung = Self.teilenOhneQuelle
            return
        }

        let fileName = meta?.originalFileName ?? PhoneOriginaldatei.dateiname(assetId: id, context: modelContext)
        let shareItem = PhonePromiseShareItem(
            id: id,
            isVideo: eintrag.isVideo,
            originalFileName: fileName,
            type: PhonePromiseShareItem.resolvedType(fileName: fileName, isVideo: eintrag.isVideo),
            localFilePath: meta?.localFilePath,
            monthKey: meta?.monthKey
        )

        var createLink: (@MainActor ([String]) -> Void)?
        var addToLink: (@MainActor ([String]) -> Void)?
        if serverVerfuegbar && ScopeActionGate(rechte: connection.keyRechte).canCreateSharedLinks {
            createLink = { ids in
                sharedLinkAction = PhoneSharedLinkAction(kind: .create, assetIds: ids)
            }
            addToLink = { ids in
                sharedLinkAction = PhoneSharedLinkAction(kind: .add, assetIds: ids)
            }
        }
        let reportError: @MainActor @Sendable (any Error) -> Void = { error in
            fehlermeldung = error.localizedDescription
        }
        let content = PhonePromiseShareContent(
            items: [shareItem],
            apiClient: connection.apiClient,
            pipeline: connection.imagePipeline,
            modelContainer: modelContext.container,
            onCreateLink: createLink,
            onAddToLink: addToLink,
            onError: reportError
        )
        promiseShareRequest = PhonePromiseShareRequest(content: content)
    }

    // MARK: - Favorit

    private func schalteFavorit(_ eintrag: PhoneAlbumGridEintrag) {
        guard !arbeitet, let apiClient = connection.apiClient, serverVerfuegbar else { return }
        let id = eintrag.id
        let neu = !istFavorit(eintrag)
        favoritenAenderungen[id] = neu
        onFavoritGeaendert(id, neu)
        PhoneFavoritMeldung.melde(assetId: id, ist: neu)
        laufendeAktion = .favorit
        Task {
            defer { laufendeAktion = nil }
            do {
                try await apiClient.toggleFavorite(assetId: id, isFavorite: neu)
                merkeFavoritImCache(assetId: id, ist: neu)
                AppLogger.library.info("Favorit \(id, privacy: .public) auf \(neu, privacy: .public) gesetzt")
            } catch {
                favoritenAenderungen[id] = !neu
                onFavoritGeaendert(id, !neu)
                PhoneFavoritMeldung.melde(assetId: id, ist: !neu)
                AppLogger.library.error("Favorit \(id, privacy: .public) fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                meldeFehler(error, recht: KeyRechte.favorit)
            }
        }
    }

    private func merkeFavoritImCache(assetId: String, ist: Bool) {
        let descriptor = FetchDescriptor<CachedAsset>(predicate: #Predicate<CachedAsset> { $0.assetId == assetId })
        guard let cached = try? modelContext.fetch(descriptor).first else { return }
        cached.isFavorite = ist
        try? modelContext.save()
    }

    // MARK: - Löschen

    private func loesche() {
        guard !arbeitet, let eintrag = aktuellerEintrag,
              let apiClient = connection.apiClient, serverVerfuegbar else { return }
        let id = eintrag.id
        laufendeAktion = .loeschen
        Task {
            do {
                try await apiClient.deleteAssets(ids: [id], force: false)
                AppLogger.library.info("Asset \(id, privacy: .public) in den Papierkorb gelegt")
                onGeloescht(id)
                schliesseEinzelbild()
            } catch {
                laufendeAktion = nil
                AppLogger.library.error("Löschen \(id, privacy: .public) fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
                meldeFehler(error, recht: KeyRechte.loeschen)
            }
        }
    }

    // MARK: - Texte

    private static let schliessenText = String(localized: "Close")
    private static let teilenText = String(localized: "Share")
    private static let infoText = String(localized: "Info")
    private static let favoritSetzenText = String(localized: "Add to Favorites")
    private static let favoritEntfernenText = String(localized: "Remove from Favorites")
    private static let loeschenText = String(localized: "Delete")
    private static let loeschTitel = String(localized: "Move to Trash?")
    private static let loeschErklaerung =
        String(localized: "The photo moves to the server’s trash and can be restored there. Nothing is permanently deleted here.")
    private static let loeschBestaetigenText = String(localized: "Move to Trash")
    private static let abbrechenText = String(localized: "Cancel")
    private static let fehlerTitel = String(localized: "Something Went Wrong")
    private static let okText = String(localized: "OK")
    private static let offlineHinweis =
        String(localized: "No server connection: favoriting and deleting are unavailable.")
    private static let rechtFehltText =
        String(localized: "Your API key doesn’t allow this, so the button is now hidden. You can add the permission to the key in Immich.")
    private static let teilenOhneQuelle =
        String(localized: "There’s no file for this photo, and the server can’t be reached.")
}

// MARK: - Hilfstypen

enum PhoneEinzelbildAktion {
    case teilen
    case info
    case favorit
    case loeschen
}

struct PhoneTeilenGegenstand: Identifiable {
    let id = UUID()
    let url: URL
}

struct PhoneViewerAssetMeta: Equatable {
    let originalFileName: String?
    let livePhotoVideoId: String?
    let localFilePath: String?
    let monthKey: String?
    let displayTitle: String?
    let displayDate: String?
    let width: Int?
    let height: Int?
    let fromServer: Bool

    init(asset: Asset, localFilePath: String? = nil, fromServer: Bool) {
        self.originalFileName = asset.originalFileName.isEmpty ? nil : asset.originalFileName
        self.livePhotoVideoId = asset.livePhotoVideoId
        self.localFilePath = localFilePath
        self.monthKey = asset.monthKey
        let place = [asset.exifInfo?.city, asset.exifInfo?.state, asset.exifInfo?.country]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        self.displayTitle = place ?? (asset.originalFileName.isEmpty ? nil : asset.originalFileName)
        let info = PhoneAssetInfo(asset: asset)
        let parts = [info.datum, info.uhrzeit].compactMap { $0 }
        self.displayDate = parts.isEmpty ? nil : parts.joined(separator: " ")
        self.width = asset.effectiveWidth
        self.height = asset.effectiveHeight
        self.fromServer = fromServer
    }

    init(cached: CachedAsset) {
        self.originalFileName = cached.originalFileName.isEmpty ? nil : cached.originalFileName
        self.livePhotoVideoId = cached.livePhotoVideoId
        self.localFilePath = cached.localFilePath
        let asset = cached.toAsset()
        self.monthKey = asset.monthKey
        let place = [cached.city, cached.state, cached.country]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        self.displayTitle = place ?? (cached.originalFileName.isEmpty ? nil : cached.originalFileName)
        let info = PhoneAssetInfo(asset: asset)
        let parts = [info.datum, info.uhrzeit].compactMap { $0 }
        self.displayDate = parts.isEmpty ? nil : parts.joined(separator: " ")
        self.width = asset.effectiveWidth
        self.height = asset.effectiveHeight
        self.fromServer = false
    }
}

@MainActor
@Observable
final class PhoneLivePhotoRegistry {
    @ObservationIgnored private var controllers: [String: PhoneLivePhotoController] = [:]

    func controller(for assetId: String) -> PhoneLivePhotoController? {
        controllers[assetId]
    }

    func register(_ controller: PhoneLivePhotoController, for assetId: String) {
        controllers[assetId] = controller
    }

    func releaseAll() {
        for controller in controllers.values {
            controller.release()
        }
        controllers.removeAll()
    }
}

@MainActor
final class PhoneLivePhotoPrefetcher {
    private var tasks: [String: Task<Void, Never>] = [:]
    private var completed: Set<String> = []

    func prefetch(videoIDs: [String], apiClient: ImmichAPIClient) {
        let targetSet = Set(videoIDs)
        for (id, task) in tasks where !targetSet.contains(id) {
            task.cancel()
            tasks.removeValue(forKey: id)
        }
        completed = completed.intersection(targetSet)

        for videoID in videoIDs where tasks[videoID] == nil && !completed.contains(videoID) {
            let request = PhoneLivePhotoController.motionRequest(videoId: videoID, apiClient: apiClient)
            tasks[videoID] = Task { [weak self] in
                do {
                    _ = try await LiveMotions.shared.motion(videoID, request: request)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self?.completed.insert(videoID)
                        self?.tasks.removeValue(forKey: videoID)
                    }
                } catch {
                    await MainActor.run {
                        self?.tasks[videoID] = nil
                    }
                }
            }
        }
    }

    func cancelAll() {
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()
        completed.removeAll()
    }
}

enum PhoneOriginaldatei {
    @MainActor
    static func aufPlatte(assetId: String, context: ModelContext) -> URL? {
        let descriptor = FetchDescriptor<CachedAsset>(predicate: #Predicate<CachedAsset> { $0.assetId == assetId })
        guard let cached = try? context.fetch(descriptor).first else { return nil }
        return LocalFileCacheManager.localFileURL(forPath: cached.localFilePath)
    }

    @MainActor
    static func dateiname(assetId: String, context: ModelContext) -> String? {
        let descriptor = FetchDescriptor<CachedAsset>(predicate: #Predicate<CachedAsset> { $0.assetId == assetId })
        guard let cached = try? context.fetch(descriptor).first else { return nil }
        let name = cached.originalFileName
        return name.isEmpty ? nil : name
    }
}

// MARK: - Einzelseite

private struct PhoneAssetPage: View {
    let eintrag: PhoneAlbumGridEintrag
    private var assetId: String { eintrag.id }
    let isCurrentPage: Bool
    let isStepArrival: Bool
    let livePhotoVideoId: String?
    let meta: PhoneViewerAssetMeta?
    let videoPlayback: PhoneVideoPlayback
    let showsVideoControls: Bool
    let bottomSafeAreaInset: CGFloat
    let liveRegistry: PhoneLivePhotoRegistry
    let prefersHDR: Bool
    let onHDRDetected: (String, Bool) -> Void
    let onToggleChrome: () -> Void
    let onVideoPlayed: () -> Void
    let onZoomChanged: (Bool) -> Void
    let onPinchCloseChanged: (CGFloat?) -> Void
    let onPinchCloseEnded: (CGFloat) -> Bool
    let onDismissDragChanged: (CGSize) -> Void
    let onDismissDragEnded: (CGSize, CGSize) -> Void

    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext

    @State private var displayImage: UIImage?
    @State private var bildLadeFehler = false
    @State private var lokaleDatei: URL?
    @State private var dateiname: String?
    @State private var pruefungAbgeschlossen = false

    @State private var liveController = PhoneLivePhotoController()
    @AppStorage(HDRImageDecoder.enabledKey, store: AppEnvironment.defaults) private var showHDR = true

    var body: some View {
        Group {
            if eintrag.isVideo {
                if pruefungAbgeschlossen {
                    PhoneVideoPlayer(
                        assetId: assetId,
                        isCurrentPage: isCurrentPage,
                        lokaleDatei: lokaleDatei,
                        titel: meta?.displayTitle ?? dateiname,
                        datum: meta?.displayDate,
                        playback: videoPlayback,
                        showsControls: showsVideoControls,
                        bottomSafeAreaInset: bottomSafeAreaInset,
                        onToggleControls: onToggleChrome,
                        onPlayed: onVideoPlayed,
                        onZoomChanged: onZoomChanged,
                        onPinchCloseChanged: onPinchCloseChanged,
                        onPinchCloseEnded: onPinchCloseEnded,
                        onDismissDragChanged: onDismissDragChanged,
                        onDismissDragEnded: onDismissDragEnded
                    )
                } else {
                    ProgressView().tint(.white)
                }
            } else {
                bildinhalt
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            liveRegistry.register(liveController, for: assetId)
            liveController.configure(
                apiClient: connection.apiClient,
                pipeline: connection.imagePipeline,
                isOffline: connection.state.isOffline
            )
            if !eintrag.isVideo && isCurrentPage {
                liveController.arrive(
                    assetId: assetId,
                    livePhotoVideoId: livePhotoVideoId,
                    isStep: isStepArrival
                )
            }
        }
        .onDisappear {
            liveController.release()
        }
        .onChange(of: isCurrentPage) { _, istAktuell in
            guard !eintrag.isVideo else { return }
            if istAktuell {
                liveRegistry.register(liveController, for: assetId)
                liveController.configure(
                    apiClient: connection.apiClient,
                    pipeline: connection.imagePipeline,
                    isOffline: connection.state.isOffline
                )
                liveController.arrive(
                    assetId: assetId,
                    livePhotoVideoId: livePhotoVideoId,
                    isStep: isStepArrival
                )
            } else {
                liveController.stopAll(settling: 0)
            }
        }
        .onChange(of: livePhotoVideoId) { _, newVideoId in
            guard !eintrag.isVideo else { return }
            liveController.configure(
                apiClient: connection.apiClient,
                pipeline: connection.imagePipeline,
                isOffline: connection.state.isOffline
            )
            liveController.updateLivePhotoVideoIdIfNeeded(newVideoId, for: assetId)
        }
        .task(id: assetId) {
            await bestimmeQuelle()
        }
    }

    @ViewBuilder
    private var bildinhalt: some View {
        ZStack {
            PhoneZoombareFotoflaeche(
                assetId: assetId,
                image: displayImage,
                isCurrentPage: isCurrentPage,
                prefersHDR: prefersHDR,
                liveController: liveController,
                onSingleTap: onToggleChrome,
                onZoomChanged: onZoomChanged,
                onPinchCloseChanged: onPinchCloseChanged,
                onPinchCloseEnded: onPinchCloseEnded,
                onDismissDragChanged: onDismissDragChanged,
                onDismissDragEnded: onDismissDragEnded
            )

            if displayImage == nil {
                if bildLadeFehler {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.white.opacity(0.6))
                        .allowsHitTesting(false)
                } else {
                    ProgressView()
                        .tint(.white)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func bestimmeQuelle() async {
        displayImage = PhoneViewerHost.cachedImage(
            assetId: assetId,
            apiClient: connection.apiClient,
            pipeline: connection.imagePipeline
        )
        bildLadeFehler = false
        lokaleDatei = nil
        dateiname = nil
        pruefungAbgeschlossen = false

        let id = assetId
        let datei = await lokaleOriginaldatei(fuer: id)
        guard !Task.isCancelled else { return }
        lokaleDatei = datei

        guard !eintrag.isVideo else {
            dateiname = PhoneOriginaldatei.dateiname(assetId: id, context: modelContext)
            pruefungAbgeschlossen = true
            return
        }

        guard let quelle = standbildquelle(lokaleDatei: datei) else {
            AppLogger.library.error("Einzelbild \(id, privacy: .public): weder lokale Datei noch Serververbindung")
            bildLadeFehler = (displayImage == nil)
            pruefungAbgeschlossen = true
            return
        }

        AppLogger.library.info("Einzelbild \(id, privacy: .public): Quelle \(quelle.protokollName, privacy: .public)")

        if quelle.istLokal {
            if let decoded = await Self.heruntergerechnetesBild(
                bei: quelle.url,
                laengsteKante: Self.maxKantenlaenge,
                allowHDR: showHDR
            ) {
                guard !Task.isCancelled else { return }
                displayImage = decoded.image
                onHDRDetected(id, decoded.isHDR)
                pruefungAbgeschlossen = true
                return
            }
            AppLogger.library.error("Einzelbild \(id, privacy: .public): lokale Datei nicht dekodierbar, Rückfall auf den Server")
        }

        if let fernURL = connection.apiClient?.thumbnailURL(assetId: id, size: .preview) {
            let pipeline = connection.imagePipeline ?? .shared
            var geladen: UIImage?
            var versuch = 0
            while !Task.isCancelled {
                do {
                    geladen = try await pipeline.image(for: fernURL)
                    break
                } catch {
                    guard !Task.isCancelled else { return }
                    guard let pause = PhoneThumbnailWiederholung.naechstePause(
                        versuch: versuch,
                        zustand: connection.state
                    ) else {
                        break
                    }
                    versuch += 1
                    try? await Task.sleep(for: pause)
                    guard !Task.isCancelled else { return }
                    pipeline.cache.removeCachedImage(for: ImageRequest(url: fernURL))
                }
            }
            guard !Task.isCancelled else { return }
            if let geladen {
                displayImage = geladen
                if showHDR, let (previewData, _) = try? await pipeline.data(for: ImageRequest(url: fernURL)) {
                    guard !Task.isCancelled else { return }
                    let hdrResult = await Task.detached(priority: .userInitiated) {
                        HDRImageDecoder.decodeHDR(data: previewData, maxPixelSize: Int(Self.maxKantenlaenge))
                    }.value
                    guard !Task.isCancelled else { return }
                    if let hdrCGImage = hdrResult.image {
                        displayImage = UIImage(cgImage: hdrCGImage)
                        onHDRDetected(id, true)
                    } else if hdrResult.decoded {
                        onHDRDetected(id, false)
                    }
                }
            } else {
                bildLadeFehler = (displayImage == nil)
            }
        } else {
            bildLadeFehler = (displayImage == nil)
        }
        pruefungAbgeschlossen = true
    }

    private func lokaleOriginaldatei(fuer id: String) async -> URL? {
        PhoneOriginaldatei.aufPlatte(assetId: id, context: modelContext)
    }

    private func standbildquelle(lokaleDatei: URL?) -> PhoneMediaSource? {
        guard let apiClient = connection.apiClient else {
            return lokaleDatei.map { PhoneMediaSource.lokal($0) }
        }
        return .waehle(
            lokaleDatei: lokaleDatei,
            fernURL: apiClient.thumbnailURL(assetId: assetId, size: .preview),
            apiKey: apiClient.apiKey
        )
    }

    private static let maxKantenlaenge: CGFloat = 3000

    private static func heruntergerechnetesBild(bei url: URL, laengsteKante: CGFloat, allowHDR: Bool) async -> (image: UIImage, isHDR: Bool)? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: laengsteKante
            ]
            let hasHDR = HDRImageDecoder.hasHDRMetadata(source: source)
            if allowHDR && hasHDR {
                var hdrOptions = options
                hdrOptions[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToHDR
                if let hdrImage = CGImageSourceCreateThumbnailAtIndex(source, 0, hdrOptions as CFDictionary) {
                    return (UIImage(cgImage: hdrImage), true)
                }
            }
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return (UIImage(cgImage: cgImage), hasHDR)
        }.value
    }
}

/// Hält die Seiten des Einzelbilds mit der Liste der Elternansicht gleich.
enum PhoneEinzelbildSeiten {
    static func abgleich(
        alt: [PhoneAlbumGridEintrag],
        neu: [PhoneAlbumGridEintrag],
        aktuell: String?
    ) -> [PhoneAlbumGridEintrag] {
        guard let aktuell, !neu.contains(where: { $0.id == aktuell }) else { return neu }
        return alt
    }
}
