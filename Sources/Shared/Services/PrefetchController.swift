import Foundation
import Nuke
import SwiftUI

/// Controls prefetching of thumbnail images ahead of the scroll position.
/// Uses Nuke's ImagePrefetcher for efficient request deduplication and cancellation.
@Observable
@MainActor
final class PrefetchController {
    /// Disk-only Prefetcher für Sammelabrufe (z. B. Panoramen beim Start) — vermeidet
    /// unnötiges Vordekodieren hunderter nicht sichtbarer Kacheln.
    private let diskPrefetcher: ImagePrefetcher
    /// Disk-only Prefetcher für `NSCollectionViewPrefetching` direkt vor dem Viewport —
    /// hält Platte/Netz warm, ohne Hintergrundkerne oder WindowServer durch vorauseilendes
    /// Bitmap-Dekodieren in den RAM-Cache während des Scrollens auszubremsen.
    private let scrollPrefetcher: ImagePrefetcher
    private let pipeline: ImagePipeline
    private let apiClient: ImmichAPIClient
    private var visibleAssetIds = Set<String>()

    /// How many assets to prefetch ahead/behind the current viewport
    private let lookAheadCount = 80

    init(pipeline: ImagePipeline, apiClient: ImmichAPIClient) {
        self.pipeline = pipeline
        self.apiClient = apiClient
        self.diskPrefetcher = ImagePrefetcher(pipeline: pipeline, destination: .diskCache, maxConcurrentRequestCount: 8)
        self.scrollPrefetcher = ImagePrefetcher(pipeline: pipeline, destination: .diskCache, maxConcurrentRequestCount: 4)
    }

    /// Called when a thumbnail cell appears in the viewport.
    /// Triggers look-ahead prefetching for nearby assets.
    func onAppear(assetId: String, index: Int, allAssets: [Asset]) {
        visibleAssetIds.insert(assetId)
        prefetchAround(index: index, allAssets: allAssets)
    }

    /// Called when a thumbnail cell disappears from the viewport
    func onDisappear(assetId: String) {
        visibleAssetIds.remove(assetId)
    }

    /// Prefetch thumbnails in a window around the given index
    private func prefetchAround(index: Int, allAssets: [Asset]) {
        let count = allAssets.count
        guard count > 0 else { return }

        let prefetchStart = max(0, index - lookAheadCount / 4)      // Small look-behind
        let prefetchEnd = min(count, index + lookAheadCount)        // Large look-ahead
        let slice = allAssets[prefetchStart..<prefetchEnd]
        let requests = slice.map {
            var req = ImageRequest(url: apiClient.thumbnailURL(assetId: $0.id))
            req.priority = .low  // Visible cells use default .normal and win
            return req
        }
        scrollPrefetcher.startPrefetching(with: requests)
    }

    /// Prefetch specific asset IDs requested by `NSCollectionViewPrefetching`.
    func prefetch(assetIds: [String]) {
        guard !assetIds.isEmpty else { return }
        let requests = assetIds.map {
            var req = ImageRequest(url: apiClient.thumbnailURL(assetId: $0))
            req.priority = .low  // Visible cells use default .normal and win
            return req
        }
        scrollPrefetcher.startPrefetching(with: requests)
    }

    /// Cancel prefetching for assets that are no longer near the viewport
    func cancelPrefetch(assetIds: [String]) {
        guard !assetIds.isEmpty else { return }
        let urls = assetIds.map { apiClient.thumbnailURL(assetId: $0) }
        scrollPrefetcher.stopPrefetching(with: urls)
    }

    /// Stop all scroll prefetching
    func stopAll() {
        scrollPrefetcher.stopPrefetching()
    }

    // MARK: - Bulk Prefetch

    /// Kick off a one-shot prefetch of ALL thumbnails for a given asset list.
    /// Intended for small/bounded collections like panoramas or favorites.
    /// Requests are submitted at `.veryLow` priority so foreground scrolling always wins.
    func prefetchAll(_ assets: [Asset]) {
        guard !assets.isEmpty else { return }
        let requests = assets.map {
            var req = ImageRequest(url: apiClient.thumbnailURL(assetId: $0.id))
            req.priority = .veryLow
            return req
        }
        diskPrefetcher.startPrefetching(with: requests)
    }
}

// MARK: - Environment Key

private struct PrefetchControllerKey: EnvironmentKey {
    static let defaultValue: PrefetchController? = nil
}

extension EnvironmentValues {
    var prefetchController: PrefetchController? {
        get { self[PrefetchControllerKey.self] }
        set { self[PrefetchControllerKey.self] = newValue }
    }
}
