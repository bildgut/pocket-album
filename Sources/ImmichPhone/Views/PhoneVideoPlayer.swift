import AVFoundation
import Nuke
import NukeUI
import SwiftUI
import UIKit

/// Wiedergabe eines Videos auf einer Seite von `PhoneAssetView`:
/// - Rendert über `PhoneZoombareVideoflaeche` (`AVPlayerLayer`) mit Pinch-to-Zoom, Double-Tap-Zoom und Pan.
/// - Zeigt am unteren Rand `PhoneVideoBar` (Liquid Glass, 10 Keyframes via `AVAssetImageGenerator`,
///   Playhead + Scrub-Zeitblase, Mute, weißer `AVRoutePickerView`) und integriert `MPNowPlayingSession`.
/// - Nutzt für Remote-Streams `VideoStream.asset(url:headers:)` mit `apiClient.authHeaders` (ohne
///   Redirect-Header-Leak durch `AVURLAssetHTTPHeaderFieldsKey`) und räumt `StreamSession`,
///   `MPNowPlayingSession` und `AVPlayer` sauber in `beende()` ab.
/// - Erhält den lokalen Offline-Fast-Path (`lokaleDatei` / `file://`), den einmaligen Server-Fallback
///   bei defekter lokaler Datei und die Zweitbildschirm-Übergabe (`PhoneBuehne` / `PhoneVideoRolle`).
struct PhoneVideoPlayer: View {
    let assetId: String
    /// Von `PhoneAssetView` durchgereicht: `index == currentIndex`. Einzige
    /// Quelle für „diese Seite ist sichtbar".
    let isCurrentPage: Bool
    /// Die bereits geprüfte Originaldatei auf der Platte, sonst `nil`.
    let lokaleDatei: URL?
    /// Der Titel des Videos (Dateiname / Ort / Datum) für Fernseher-Bedienung und `NowPlaying`.
    let titel: String?
    /// Optionales Aufnahmedatum / Untertitel für `AVPlayerItem.nowPlayingInfo`.
    var datum: String? = nil
    /// Gemeinsamer Wiedergabe-Controller aus `PhoneAssetView` (optional für Abwärtskompatibilität).
    var playback: PhoneVideoPlayback? = nil
    /// Ob die Steuerleiste (`PhoneVideoBar`) sichtbar ist (von Chrome-Toggle & Dismiss-Gesten gesteuert).
    var showsControls: Bool = true
    var bottomSafeAreaInset: CGFloat = 0
    var onToggleControls: (() -> Void)? = nil
    var onPlayed: (() -> Void)? = nil
    var onZoomChanged: ((Bool) -> Void)? = nil
    var onPinchCloseChanged: ((CGFloat?) -> Void)? = nil
    var onPinchCloseEnded: ((CGFloat) -> Bool)? = nil
    var onDismissDragChanged: ((CGSize) -> Void)? = nil
    var onDismissDragEnded: ((CGSize, CGSize) -> Void)? = nil

    private static let buehnenHinweis = String(localized: "Playing on TV")
    private static let ohneTitel = String(localized: "Video")
    private static let beendenLabel = String(localized: "Stop Playback")

    @Environment(ConnectionManager.self) private var connection

    private let buehne = PhoneBuehne.geteilt

    private var rolle: PhoneVideoRolle {
        .fuer(zweitbildschirmAngeschlossen: buehne.angeschlossen)
    }

    @State private var ownPlayback = PhoneVideoPlayback()
    @State private var player: AVPlayer?
    @State private var streamSession: StreamSession?
    @State private var fehler: String?
    @State private var knopf = PhoneAbspielknopf.fortsetzen
    @State private var spielstandBeobachtung: Task<Void, Never>?
    @State private var lokalesStandbild: UIImage?
    @State private var lokalGescheitert = false
    @State private var statusBeobachtung: Task<Void, Never>?
    @GestureState private var posterPinchScale: CGFloat = 1.0

    private var activePlayback: PhoneVideoPlayback {
        playback ?? ownPlayback
    }

    var body: some View {
        ZStack {
            if let player {
                if rolle.zeigtVideoAufTelefon {
                    PhoneZoombareVideoflaeche(
                        spieler: player,
                        posterImage: lokalesStandbild,
                        isScrubbing: activePlayback.isScrubbing,
                        onSingleTap: { onToggleControls?() },
                        onZoomChanged: { zoomed in
                            onZoomChanged?(zoomed)
                        },
                        onPinchCloseChanged: { scale in
                            onPinchCloseChanged?(scale)
                        },
                        onPinchCloseEnded: { scale in
                            onPinchCloseEnded?(scale) ?? false
                        },
                        onDismissDragChanged: { moved in
                            onDismissDragChanged?(moved)
                        },
                        onDismissDragEnded: { moved, vel in
                            onDismissDragEnded?(moved, vel)
                        }
                    )
                    .overlay(alignment: .bottom) {
                        if showsControls {
                            PhoneVideoBar(playback: activePlayback) {
                                onPlayed?()
                            }
                            .frame(maxWidth: 640)
                            .padding(.horizontal, 20)
                            .padding(.bottom, bottomSafeAreaInset + 16)
                            .transition(.opacity)
                        }
                    }
                } else {
                    // Das Bild läuft auf dem Fernseher; hier stehen die Knöpfe.
                    bedienungAufDerBuehne(player)
                }
            } else {
                standbildMitStartknopf
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: lokaleDatei) {
            await ladeLokalesStandbild()
        }
        .onChange(of: isCurrentPage) { _, istAktuell in
            if !istAktuell {
                beende()
                lokalGescheitert = false
                fehler = nil
            }
        }
        .onDisappear {
            beende()
            lokalGescheitert = false
            fehler = nil
        }
        .onChange(of: rolle) { alt, neu in
            switch PhoneVideoRolle.schritt(von: alt, nach: neu, spielerVorhanden: player != nil) {
            case .nichts:
                break
            case .uebergeben:
                if let player { buehne.zeige(spieler: player) }
            case .zuruecknehmen:
                if let player { buehne.nimmSpielerZurueck(player) }
            }
        }
        .onChange(of: titel) { _, neuerTitel in
            guard player != nil else { return }
            activePlayback.nameForNowPlaying(neuerTitel ?? Self.ohneTitel, itemID: assetId)
        }
        .onChange(of: datum) { _, neuesDatum in
            guard player != nil, let neuesDatum, !neuesDatum.isEmpty else { return }
            activePlayback.dateForNowPlaying(neuesDatum, itemID: assetId)
        }
    }

    // MARK: - Standbild (kein Autostart)

    private var standbildMitStartknopf: some View {
        ZStack {
            if let lokalesStandbild {
                Image(uiImage: lokalesStandbild)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                LazyImage(url: connection.apiClient?.thumbnailURL(assetId: assetId, size: .preview)) { state in
                    if let image = state.image {
                        image.resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Color.clear
                    }
                }
                .pipeline(connection.imagePipeline ?? .shared)
            }

            VStack(spacing: 12) {
                Button {
                    starte()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(.thinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play Video")

                if let fehler {
                    Text(verbatim: fehler)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
        }
        .contentShape(Rectangle())
        .background {
            PhoneDismissPanSurface(
                onSingleTap: { onToggleControls?() },
                onDismissDragChanged: { moved in onDismissDragChanged?(moved) },
                onDismissDragEnded: { moved, vel in onDismissDragEnded?(moved, vel) }
            )
        }
        .scaleEffect(min(1.0, max(0.5, posterPinchScale)))
        .simultaneousGesture(
            MagnifyGesture()
                .updating($posterPinchScale) { value, state, _ in
                    if value.magnification < 1.0 {
                        state = value.magnification
                    }
                }
                .onChanged { value in
                    if value.magnification < 0.99 {
                        onPinchCloseChanged?(value.magnification)
                    } else {
                        onPinchCloseChanged?(nil)
                    }
                }
                .onEnded { value in
                    if value.magnification < 0.99 {
                        _ = onPinchCloseEnded?(value.magnification)
                    }
                }
        )
    }

    // MARK: - Zweitbildschirm-Bedienung

    private func bedienungAufDerBuehne(_ spieler: AVPlayer) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 28) {
                Label {
                    Text(Self.buehnenHinweis)
                } icon: {
                    Image(systemName: "tv")
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Marke.akzent)

                Text(verbatim: titel ?? Self.ohneTitel)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                if let lokalesStandbild {
                    Image(uiImage: lokalesStandbild)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack(spacing: 32) {
                    Button {
                        let tipp = knopf.getippt()
                        switch tipp.wirkung {
                        case .anhalten: spieler.pause()
                        case .abspielen: spieler.play()
                        }
                        knopf = tipp.danach
                    } label: {
                        Image(systemName: knopf.symbol)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 72, height: 72)
                            .background(.thinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(knopf.beschriftung)

                    Button {
                        beende()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 72, height: 72)
                            .background(.thinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Self.beendenLabel)
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 72)
        }
    }

    // MARK: - Beobachter & Quelle

    private func beobachteSpielstand(_ spieler: AVPlayer) {
        spielstandBeobachtung?.cancel()
        spielstandBeobachtung = Task { @MainActor in
            for await status in PhoneKVOStrom.werte(von: spieler, \.timeControlStatus) {
                guard !Task.isCancelled else { return }
                knopf = .fuer(spielstand: status)
            }
        }
    }

    private func ladeLokalesStandbild() async {
        guard let lokaleDatei else {
            lokalesStandbild = nil
            return
        }
        let bild = await PhoneVideoPoster.bild(fuer: lokaleDatei)
        guard !Task.isCancelled else { return }
        if bild == nil {
            AppLogger.library.error(
                "Standbild lokal nicht gewinnbar \(assetId, privacy: .public), Rückfall auf den Server"
            )
        }
        lokalesStandbild = bild
    }

    private func starte() {
        guard let quelle = wiedergabequelle else {
            fehler = String(localized: "No connection to the server.")
            AppLogger.library.error("Video ohne Quelle angefordert: \(assetId, privacy: .public)")
            return
        }
        fehler = nil
        aktiviereTonsitzung()

        let activeSession: StreamSession
        if quelle.isLocal {
            streamSession?.invalidate()
            streamSession = nil
            activeSession = .shared
        } else {
            streamSession?.invalidate()
            let dedicated = StreamSession()
            streamSession = dedicated
            activeSession = dedicated
        }

        let urlAsset = quelle.makeAsset(streamSession: activeSession)
        let element = AVPlayerItem(asset: urlAsset)
        let neuerPlayer = AVPlayer(playerItem: element)

        // Unverzichtbar für die eigene `AVPlayerLayer` auf `PhoneBuehne` (kein Header-Verlust an Apple TV).
        neuerPlayer.allowsExternalPlayback = false

        player = neuerPlayer
        if rolle.speistBuehne {
            buehne.zeige(spieler: neuerPlayer)
        }

        activePlayback.nameForNowPlaying(titel ?? Self.ohneTitel, itemID: assetId)
        if let datum, !datum.isEmpty {
            activePlayback.dateForNowPlaying(datum, itemID: assetId)
        }
        if let posterCG = resolvedNowPlayingPosterCGImage() {
            activePlayback.pictureForNowPlaying(posterCG, itemID: assetId)
        }
        activePlayback.attach(neuerPlayer, itemID: assetId)

        knopf = .pausieren
        beobachteSpielstand(neuerPlayer)
        neuerPlayer.play()
        onPlayed?()
        AppLogger.library.info(
            "Videowiedergabe \(assetId, privacy: .public): Quelle \(quelle.logName, privacy: .public), Ziel \(rolle.speistBuehne ? "Zweitbildschirm" : "Telefon", privacy: .public)"
        )

        beobachteFehlschlag(element, warLokal: quelle.isLocal)
    }

    private func resolvedNowPlayingPosterCGImage() -> CGImage? {
        if let cg = lokalesStandbild?.cgImage {
            return cg
        }
        guard let apiClient = connection.apiClient else { return nil }
        let pipeline = connection.imagePipeline ?? .shared
        for size in [ThumbnailSize.preview, ThumbnailSize.thumbnail] {
            let url = apiClient.thumbnailURL(assetId: assetId, size: size)
            if let cached = pipeline.cache[ImageRequest(url: url)]?.image.cgImage {
                return cached
            }
        }
        return nil
    }

    private func beobachteFehlschlag(_ element: AVPlayerItem, warLokal: Bool) {
        statusBeobachtung?.cancel()
        statusBeobachtung = Task { @MainActor in
            for await status in PhoneKVOStrom.werte(von: element, \.status) {
                guard !Task.isCancelled else { return }
                guard status == .failed else { continue }
                let grund = element.error?.localizedDescription ?? "unbekannt"
                AppLogger.library.error(
                    "Wiedergabe fehlgeschlagen \(assetId, privacy: .public) (\(warLokal ? "Platte" : "Server", privacy: .public)): \(grund, privacy: .public)"
                )

                if warLokal, !lokalGescheitert, connection.apiClient != nil {
                    lokalGescheitert = true
                    beende()
                    starte()
                    return
                }

                beende()
                fehler = warLokal
                    ? String(localized: "This video can’t be played.")
                    : String(localized: "This video can’t be loaded right now.")
                return
            }
        }
    }

    private var wiedergabequelle: PhoneVideoStreamSource? {
        PhoneVideoStreamSource.resolve(
            assetId: assetId,
            localFile: lokaleDatei,
            localFailed: lokalGescheitert,
            apiClient: connection.apiClient
        )
    }

    private func beende() {
        statusBeobachtung?.cancel()
        statusBeobachtung = nil
        spielstandBeobachtung?.cancel()
        spielstandBeobachtung = nil

        activePlayback.detach(itemID: assetId)

        if let laufender = player {
            laufender.pause()
            laufender.replaceCurrentItem(with: nil)
            buehne.nimmSpielerZurueck(laufender)
            player = nil
        }

        streamSession?.invalidate()
        streamSession = nil

        onZoomChanged?(false)
        knopf = .fortsetzen
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func aktiviereTonsitzung() {
        do {
            let sitzung = AVAudioSession.sharedInstance()
            try sitzung.setCategory(.playback, mode: .moviePlayback)
            try sitzung.setActive(true)
        } catch {
            AppLogger.library.error("AVAudioSession .playback fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }
}
