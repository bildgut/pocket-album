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
            PhoneAlbumTileBody(album: album, badge: badge, coverURL: coverURL, pipeline: explicitPipeline)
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
            pipeline: connection.imagePipeline ?? .shared
        )
    }
}

private struct PhoneAlbumTileBody: View {
    let album: Album
    let badge: OfflineBadge
    let coverURL: URL?
    let pipeline: ImagePipeline

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        cover
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                Image(systemName: badge.symbolName)
                    .font(.caption.weight(.semibold))
                    .padding(6)
                    .background(.thinMaterial, in: Circle())
                    .padding(8)
                    .accessibilityLabel(badge.label)
            }
            Text(PhoneAlbumSections.anzeigename(fuer: album))
                .font(.subheadline.weight(.medium)).lineLimit(2)
            Text(album.assetCount.formatted()).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var cover: some View {
        if let coverURL {
            LazyImage(url: coverURL) { state in
                if let image = state.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    platzhalter
                }
            }
            .pipeline(pipeline)
        } else {
            platzhalter
        }
    }

    private var platzhalter: some View {
        Rectangle().fill(Marke.akzent.opacity(0.15))
            .overlay(Image(systemName: "photo.on.rectangle").foregroundStyle(Marke.akzent))
    }
}
