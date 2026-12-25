import Foundation
import Nuke
import SwiftData

/// Legt die Rasterkacheln aller offline gehaltenen Fotos in Nukes Disk-Cache.
///
/// Der ``OfflineDownloadManager`` lädt Originale und Vorschauen, aber keine
/// Thumbnails — und `PhoneGridTile` zeichnet nur das Server-Thumbnail. Offline
/// blieben deshalb alle Kacheln leer, die man online nie gesehen hatte, obwohl die
/// Datei auf dem Gerät lag (Gerätebefund 26.10.2026, Fotos-Reiter im Flugmodus).
/// Dieselbe URL wie in der Kachel, also derselbe Cache-Schlüssel; schon gecachte
/// liest Nuke von der Platte, statt sie neu zu laden.
@MainActor
final class PhoneOfflineThumbnailWaermer {
    private var prefetcher: PhoneCoverPrefetcher?
    private var vorbereitungsTask: Task<Void, Never>?

    isolated deinit {
        stop()
    }

    func stop() {
        vorbereitungsTask?.cancel()
        vorbereitungsTask = nil
        prefetcher?.stop()
        prefetcher = nil
    }

    func waerme(connection: ConnectionManager, container: ModelContainer) {
        stop()
        guard connection.state.isConnected,
              let client = connection.apiClient,
              let pipeline = connection.imagePipeline else {
            prefetcher = nil
            return
        }
        vorbereitungsTask = Task { [weak self] in
            let uncachedUrls: [URL] = await Task.detached(priority: .utility) {
                let bgContext = ModelContext(container)
                let pins = OfflinePinStore.allPins(in: bgContext)
                let allUrls = Self.urls(assetIds: pins.map(\.assetIds)) {
                    client.thumbnailURL(assetId: $0, size: .thumbnail)
                }
                return allUrls.filter { url in
                    !pipeline.cache.containsData(for: ImageRequest(url: url))
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            guard !uncachedUrls.isEmpty else {
                self.prefetcher = nil
                return
            }
            let neu = PhoneCoverPrefetcher(pipeline: pipeline)
            self.prefetcher = neu
            neu.warm(uncachedUrls)
            AppLogger.cache.info("Offline-Thumbnails vorgewärmt: \(uncachedUrls.count, privacy: .public)")
        }
    }

    /// Ein Foto kann in mehreren Vermerken stehen (Favorit und „Letzte Tage“) —
    /// je URL einmal, in der Reihenfolge der Vermerke.
    nonisolated static func urls(assetIds: [[String]], url: (String) -> URL) -> [URL] {
        var gesehen = Set<String>()
        return assetIds.joined().filter { gesehen.insert($0).inserted }.map(url)
    }
}
