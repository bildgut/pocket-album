import Foundation
import SwiftData

extension SyncEngine {
    // MARK: - EXIF Backfill
    //
    // Runs after a sync to populate missing EXIF data (cameraModel, city, lensModel, …)
    // for assets that were synced before `withExif: true` was added to the API calls.
    // Uses searchAssets in pages — no single-asset calls needed.

    // `exifBackfillIfNeeded` stand hier. Sie lief per `guard exifBackfillCompletedAt == nil`
    // genau einmal im App-Leben, paginierte über die *gesamte* Bibliothek und machte pro
    // Asset eine eigene SwiftData-Abfrage — bei 155.000 Assets 155 Requests und 155.000
    // Roundtrips. Ihr Fortschrittsnenner zählte zudem Assets mit, die nie EXIF haben
    // konnten, weshalb der Balken stehenblieb und dann auf „fertig" sprang.
    //
    // Ersetzt durch `exifCatchUp` (oben, begrenzt auf die Änderungen eines Syncs) und
    // `ExifRepairService` (manuell auslösbar, abbrechbar, fortsetzbar, ehrlich gezählt).
    // `exifCatchUp` ist inzwischen ebenfalls Geschichte: EXIF kommt als `AssetExifsV1`
    // direkt über den Stream.

    // MARK: - Album Sync

    /// Fetch owned + shared albums and mirror them into SwiftData.
    /// Posts `.albumsDidChange` when anything actually changed, so the sidebar
    /// and open album views refresh without user interaction. Used by BOTH
    /// delta paths — the stream API only covers assets, not albums.
    func syncAlbumsToCache() async throws {
        async let albumsFetch = apiClient.getAlbums()
        async let sharedAlbumsFetch = apiClient.getSharedAlbums()
        let (albums, sharedAlbums) = try await (albumsFetch, sharedAlbumsFetch)

        let container = modelContext.container
        let changed = try await Task.detached(priority: .userInitiated) {
            try applyAlbumSync(owned: albums, shared: sharedAlbums, container: container)
        }.value

        if changed {
            AppLogger.sync.info("Album sync: server-side album changes applied — notifying UI")
            // "source: sync" → the cache already holds fresh server data, so the
            // UI only needs a cache reload, not another round of API fetches.
            NotificationCenter.default.post(
                name: .albumsDidChange,
                object: nil,
                userInfo: ["source": "sync"]
            )
        }

        // Album membership is the one thing neither the stream nor this call returns —
        // it needs a request per album. We already have every album's updatedAt and
        // assetCount here, which is exactly the change signal the indexer diffs against,
        // so this is the natural place to kick it off. Detached and unawaited: the first
        // full fill takes minutes and must never hold up a sync cycle.
        let allAlbums = albums + sharedAlbums
        let capturedClient = apiClient
        Task.detached(priority: .background) {
            await AlbumMembershipIndexer.shared.refresh(albums: allAlbums, apiClient: capturedClient)
        }

        // Albums deleted server-side are already gone from SwiftData (applyAlbumSync);
        // drop their membership rows too, or they'd linger forever — staleAlbumIds only
        // looks at albums that still exist.
        let serverAlbumIds = Set(allAlbums.map(\.id))
        let albumMembership = self.albumMembership
        Task.detached(priority: .background) {
            for albumId in albumMembership.indexedAlbumIds()
            where !serverAlbumIds.contains(albumId) {
                albumMembership.removeAlbum(albumId: albumId)
            }
        }
    }

    // MARK: - Stack Sync

    /// Fetch all stacks from Immich and apply them to GridIndexStore.
    /// Child assets receive isStackChild = 1 (hidden from main timeline),
    /// and primary assets receive their stack badge text (e.g. "JPEG + RAW").
    func syncStacksToCache() async {
        do {
            let stacks = try await apiClient.getStacks()
            let gridIndex = self.gridIndex
            let geaendert = await Task.detached(priority: .utility) {
                gridIndex.applyStacks(stacks)
            }.value
            AppLogger.sync.info("Stack sync: applied \(stacks.count) stacks to GridIndexStore (\(geaendert.count) assets changed)")
            // Nur bei echter Änderung und mit IDs: Das Raster blendet dann
            // gezielt Kinder aus bzw. ein, statt bei jedem Sync neu zu laden.
            if !geaendert.isEmpty {
                NotificationCenter.default.post(name: .assetsDidChange, object: nil, userInfo: ["ids": geaendert])
            }
        } catch {
            AppLogger.sync.warning("Stack sync failed (non-fatal): \(error)")
        }
    }
}
