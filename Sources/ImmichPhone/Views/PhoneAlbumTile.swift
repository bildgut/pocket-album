import Nuke
import NukeUI
import SwiftUI

/// Eine Kachel im Albumraster: quadratisches Titelbild, Offline-Abzeichen in
/// der Ecke, Name und Anzahl darunter. Reiner Wertetyp ohne eigenen Zugriff
/// auf `AlbumManager`/`PhoneOfflineModel` — `PhoneAlbumGridView` reicht Bild-URL
/// und Abzeichen fertig berechnet herein, damit die Kachel unabhängig vom
/// Offline-Modell bleibt. Die Nuke-Pipeline holt sich die Kachel dagegen
/// selbst aus der Umgebung — siehe Kommentar unten, warum das genau hier
/// passieren muss.
struct PhoneAlbumTile: View {
    let album: Album
    let badge: OfflineBadge
    let coverURL: URL?
    var explicitPipeline: ImagePipeline? = nil

    var body: some View {
        if let explicitPipeline {
            PhoneAlbumTileBody(
                album: album,
                badge: badge,
                coverURL: coverURL,
                pipeline: explicitPipeline,
                connectionState: .disconnected
            )
        } else {
            PhoneAlbumTileEnvWrapper(album: album, badge: badge, coverURL: coverURL)
        }
    }
}

private struct PhoneAlbumTileEnvWrapper: View {
    let album: Album
    let badge: OfflineBadge
    let coverURL: URL?

    @Environment(ConnectionManager.self) private var connection

    var body: some View {
        PhoneAlbumTileBody(
            album: album,
            badge: badge,
            coverURL: coverURL,
            pipeline: connection.imagePipeline ?? .shared,
            connectionState: connection.state
        )
    }
}

private struct PhoneAlbumTileBody: View {
    private struct WiederholungsSchluessel: Equatable {
        let albumId: String
        let versuch: Int
    }

    let album: Album
    let badge: OfflineBadge
    let coverURL: URL?
    let pipeline: ImagePipeline
    let connectionState: ConnectionState

    @State private var wiederholungen = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        cover
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                if album.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(6)
                        .background(.thinMaterial, in: Circle())
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .accessibilityLabel(Text("Pinned"))
                }
                if badge != .cloud {
                    Image(systemName: badge.symbolName)
                        .font(.caption.weight(.semibold))
                        .padding(6)
                        .background(.thinMaterial, in: Circle())
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .accessibilityLabel(badge.label)
                }
            }
            Text(PhoneAlbumSections.anzeigename(fuer: album))
                .font(.subheadline.weight(.medium)).lineLimit(2)
            Text(album.assetCount.formatted()).font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: coverURL) { _, _ in
            wiederholungen = 0
        }
    }

    @ViewBuilder private var cover: some View {
        if let coverURL {
            LazyImage(url: coverURL) { state in
                if let image = state.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else if state.error != nil {
                    platzhalter
                        .task(id: WiederholungsSchluessel(albumId: album.id, versuch: wiederholungen)) {
                            if let pause = PhoneThumbnailWiederholung.naechstePause(
                                versuch: wiederholungen,
                                zustand: connectionState
                            ) {
                                try? await Task.sleep(for: pause)
                                guard !Task.isCancelled else { return }
                                pipeline.cache.removeCachedImage(for: ImageRequest(url: coverURL))
                                wiederholungen += 1
                            }
                        }
                } else {
                    platzhalter
                }
            }
            .pipeline(pipeline)
            .id(wiederholungen)
        } else {
            platzhalter
        }
    }

    private var platzhalter: some View {
        Rectangle().fill(Marke.akzent.opacity(0.15))
            .overlay(Image(systemName: "photo.on.rectangle").foregroundStyle(Marke.akzent))
    }
}
