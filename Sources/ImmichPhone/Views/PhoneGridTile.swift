import Nuke
import NukeUI
import SwiftUI

/// Eine quadratische Rasterkachel: Thumbnail, Platzhalter solange nichts da ist,
/// und bei einem Video das Abzeichen mit der Laufzeit.
///
/// Layout ohne `GeometryReader` über `Color.clear.aspectRatio(1, contentMode: .fit).overlay(...)`
/// sowie optionaler Direktübergabe von URL/Pipeline, damit Zellen weder doppelte
/// Layout-Pässe noch `@Environment(ConnectionManager.self)`-Invalidationen auslösen.
struct PhoneGridTile: View, Identifiable {

    let eintrag: PhoneAlbumGridEintrag
    nonisolated var id: String { eintrag.id }

    private let explicitThumbnailURL: URL?
    private let explicitPipeline: ImagePipeline?
    private let explicitConnectionState: ConnectionState?
    private let usesExplicitConfiguration: Bool

    init(eintrag: PhoneAlbumGridEintrag) {
        self.eintrag = eintrag
        self.explicitThumbnailURL = nil
        self.explicitPipeline = nil
        self.explicitConnectionState = nil
        self.usesExplicitConfiguration = false
    }

    init(
        eintrag: PhoneAlbumGridEintrag,
        thumbnailURL: URL?,
        pipeline: ImagePipeline,
        connectionState: ConnectionState = .disconnected
    ) {
        self.eintrag = eintrag
        self.explicitThumbnailURL = thumbnailURL
        self.explicitPipeline = pipeline
        self.explicitConnectionState = connectionState
        self.usesExplicitConfiguration = true
    }

    var body: some View {
        Group {
            if usesExplicitConfiguration {
                PhoneGridTileBody(
                    eintrag: eintrag,
                    url: explicitThumbnailURL,
                    pipeline: explicitPipeline ?? .shared,
                    connectionState: explicitConnectionState ?? .disconnected
                )
            } else {
                PhoneGridTileEnvWrapper(eintrag: eintrag)
            }
        }
        .phoneViewerZoomAnchor(assetId: eintrag.id)
    }

    @ViewBuilder
    static func videoAbzeichen(dauer: String?) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "play.fill")
                .font(.caption2.weight(.bold))
            if let dauer {
                Text(dauer)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 1.5, y: 0.5)
        .padding(.horizontal, 5)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background(alignment: .bottom) {
            LinearGradient(
                colors: [.clear, .black.opacity(0.45)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 28)
            .allowsHitTesting(false)
        }
    }

    /// Setzen die Aufrufer an ihrem Button, nicht diese Kachel an sich selbst.
    static func beschriftung(fuer eintrag: PhoneAlbumGridEintrag) -> String {
        guard eintrag.isVideo else { return String(localized: "Photo") }
        guard let dauer = eintrag.dauerKurz else { return String(localized: "Video") }
        return String(localized: "Video, \(dauer)")
    }

    static var platzhalter: some View {
        Rectangle().fill(Marke.akzent.opacity(0.12))
    }
}

private struct PhoneGridTileEnvWrapper: View {
    let eintrag: PhoneAlbumGridEintrag
    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        PhoneGridTileBody(
            eintrag: eintrag,
            url: connection.apiClient?.thumbnailURL(assetId: eintrag.id, size: .thumbnail),
            pipeline: connection.imagePipeline ?? .shared,
            connectionState: connection.state
        )
    }
}

/// Zeitplan für automatische Wiederholungen, wenn ein frisch hochgeladenes Asset
/// auf dem Server noch sein Thumbnail/Preview erzeugt (~0,5–4 s).
enum PhoneThumbnailWiederholung {
    /// Begrenzt auf 3 Versuche (~12 s gesamt), damit dauerhaft defekte Assets
    /// keine Endlosschleife auslösen.
    static let verzoegerungen: [Duration] = [
        .milliseconds(1500),
        .milliseconds(3500),
        .milliseconds(7000)
    ]

    static func naechstePause(versuch: Int, zustand: ConnectionState) -> Duration? {
        guard zustand.isConnected, versuch >= 0, versuch < verzoegerungen.count else {
            return nil
        }
        return verzoegerungen[versuch]
    }
}

private struct PhoneGridTileBody: View {
    private struct WiederholungsSchluessel: Equatable {
        let assetId: String
        let versuch: Int
    }

    let eintrag: PhoneAlbumGridEintrag
    let url: URL?
    let pipeline: ImagePipeline
    let connectionState: ConnectionState

    @State private var wiederholungen = 0

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let url {
                    LazyImage(url: url) { imgState in
                        if let image = imgState.image {
                            image.resizable().aspectRatio(contentMode: .fill)
                        } else if let fehler = imgState.error {
                            PhoneGridTile.platzhalter
                                .task(id: WiederholungsSchluessel(assetId: eintrag.id, versuch: wiederholungen)) {
                                    if let pause = PhoneThumbnailWiederholung.naechstePause(
                                        versuch: wiederholungen,
                                        zustand: connectionState
                                    ) {
                                        try? await Task.sleep(for: pause)
                                        guard !Task.isCancelled else { return }
                                        pipeline.cache.removeCachedImage(for: ImageRequest(url: url))
                                        wiederholungen += 1
                                    } else {
                                        ThumbnailFehlerJournal.melde(
                                            assetId: eintrag.id,
                                            fehler: fehler,
                                            zustand: connectionState
                                        )
                                    }
                                }
                        } else {
                            PhoneGridTile.platzhalter
                        }
                    }
                    .pipeline(pipeline)
                    .id(wiederholungen)
                } else {
                    PhoneGridTile.platzhalter
                }
            }
            .onChange(of: eintrag.id) { _, _ in
                wiederholungen = 0
            }
            .onChange(of: url) { _, _ in
                wiederholungen = 0
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if eintrag.isVideo {
                    PhoneGridTile.videoAbzeichen(dauer: eintrag.dauerKurz)
                }
            }
            .accessibilityElement(children: .ignore)
    }
}
