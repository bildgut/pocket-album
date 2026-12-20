import SwiftUI

/// Ziel der Favoriten-Kachel im Albumraster. Ein eigener Typ statt eines
/// `String`-Werts, damit `navigationDestination(for:)` nicht mit anderen
/// Zeichenketten-Zielen kollidiert.
struct PhoneFavoritenZiel: Hashable {}

/// Die Kachel „Favoriten“ über den Albumabschnitten. Breit statt quadratisch:
/// Als erste Rasterzelle stünde sie neben dem ersten Album eines Abschnitts
/// und risse dessen Überschrift auseinander.
struct PhoneFavoritenKachel: View {
    /// Offline-Zustand der Favoriten; `.cloud` zeigt nichts an.
    var badge: OfflineBadge = .cloud

    /// Online immer (ohne Suchbegriff); offline nur mit Offline-Vermerk. Bis
    /// 26.10.2026 verschwand die Kachel offline ganz, obwohl die Favoriten auf dem
    /// iPhone lagen — die Regel stammte aus der Zeit vor den Offline-Quellen.
    static func sichtbar(suchtext: String, istOffline: Bool, hatClient: Bool, offlineGespeichert: Bool) -> Bool {
        guard suchtext.isEmpty, hatClient else { return false }
        return !istOffline || offlineGespeichert
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "star.fill")
                .font(.title2)
                .foregroundStyle(Theme.favorite)
                .frame(width: 52, height: 52)
                .background(Theme.favorite.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(PhoneOrtsTexts.favoriten)
                .font(.headline)
                .foregroundStyle(.primary)
            Spacer()
            if badge != .cloud {
                Image(systemName: badge.symbolName)
                    .foregroundStyle(badge == .failed ? Color.orange : Marke.akzent)
                    .accessibilityLabel(badge.label)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// Alle Favoriten als Raster mit Tagesüberschriften — derselbe `PhonePhotoFeed`
/// wie im Reiter „Fotos“, nur mit der Auswahl „nur Favoriten“. Kein eigener
/// Such- oder Lade-Code: Der Filter `isFavorite` steckt schon in
/// ``PhoneSuchAuswahl/searchFilter(type:)``.
///
/// Der Feed gehört dieser Ansicht (`@State`), nicht `PhoneRootView`: Die
/// Favoriten sind ein Ziel im Alben-Stapel, kein Reiter, und sollen beim
/// Wiederkommen frisch sein — ein gerade entfernter Stern wäre sonst noch da.
struct PhoneFavoritenView: View {

    let apiClient: ImmichAPIClient

    @Environment(ConnectionManager.self) private var connection
    @State private var feed = PhonePhotoFeed()
    @State private var collageAuswahl = PhoneCollageAuswahl()
    @State private var collageAnfrage: PhoneCollageAnfrage?

    private var istOffline: Bool { connection.state.isOffline }

    var body: some View {
        Group {
            if istOffline {
                // Ohne Netz der gespeicherte Bestand, wie bei „Letzte Tage“.
                PhoneZuletztInhalt(kind: .favoriten, targetId: OfflineQuellenFilter.favoritenTargetId,
                                   leerText: String(localized: "Favorites load directly from the server."))
            } else {
                PhoneFeedScrollContainer(
                    feed: feed,
                    apiClient: apiClient,
                    istOffline: istOffline,
                    auswahl: collageAuswahl
                ) {
                    leerzustand
                }
            }
        }
        .navigationTitle(PhoneOrtsTexts.favoriten)
        .navigationBarTitleDisplayMode(.inline)
        .offlineQuelleKnopf(kind: .favoriten, targetId: OfflineQuellenFilter.favoritenTargetId,
                            titel: PhoneOrtsTexts.favoriten)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !istOffline {
                PhoneCollageOverlayPill(auswahl: collageAuswahl) {
                    collageAnfrage = PhoneCollageAnfrage(
                        photos: collageAuswahl.inputs(aus: feed),
                        albumTitle: PhoneOrtsTexts.favoriten
                    )
                }
            }
        }
        .toolbar(collageAuswahl.istAktiv ? .hidden : .visible, for: .tabBar)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: collageAuswahl.istAktiv)
        .fullScreenCover(item: $collageAnfrage) { anfrage in
            PhoneBentoCollageSheet(
                photos: anfrage.photos,
                albumTitle: anfrage.albumTitle,
                apiClient: apiClient,
                onDone: { collageAuswahl.beende() },
                onPhotosChanged: { collageAuswahl.sync(ids: $0) }
            )
        }
        .refreshable {
            await feed.ladeVonVorne(apiClient: apiClient)
        }
        .task(id: apiClient.baseURL) {
            guard !istOffline else { return }
            await feed.setzeAuswahl(PhoneSuchAuswahl.leer.mitFavoriten(true), apiClient: apiClient)
        }
    }

    @ViewBuilder
    private var leerzustand: some View {
        if let fehler = feed.fehler {
            ContentUnavailableView(
                "Favorites Unavailable",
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
            ContentUnavailableView(
                "No Favorites",
                systemImage: "star",
                description: Text("Tap the star on a photo to find it here.")
            )
        } else {
            ContentUnavailableView {
                ProgressView()
            } description: {
                Text("Loading favorites…")
            }
        }
    }
}
