@preconcurrency import FileProvider
import Foundation
import os

final class ImmichFileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderEnumerator")

    private let containerIdentifier: NSFileProviderItemIdentifier
    private let apiClient: ImmichFileProviderAPIClient
    private let cache: ImmichFileProviderMetadataCache
    private let nameStore: ImmichFileProviderNameStore
    private let uploadCoordinator: ImmichFileProviderUploadCoordinator?

    private let stateLock = NSLock()
    private var activeTasks: [Task<Void, Never>] = []
    private var usedFilenames = Set<String>()
    private var isInvalidated = false

    init(
        containerIdentifier: NSFileProviderItemIdentifier,
        apiClient: ImmichFileProviderAPIClient = .shared,
        cache: ImmichFileProviderMetadataCache = .shared,
        nameStore: ImmichFileProviderNameStore = .shared,
        uploadCoordinator: ImmichFileProviderUploadCoordinator? = nil
    ) {
        self.containerIdentifier = containerIdentifier
        self.apiClient = apiClient
        self.cache = cache
        self.nameStore = nameStore
        self.uploadCoordinator = uploadCoordinator
        super.init()
    }

    func invalidate() {
        stateLock.lock()
        isInvalidated = true
        let tasks = activeTasks
        activeTasks.removeAll()
        stateLock.unlock()
        tasks.forEach { $0.cancel() }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let pageSize = min(max(observer.suggestedPageSize ?? 200, 50), 500)
        let cursor = decodeCursor(from: page)
        if cursor == nil {
            resetUsedFilenames()
        }

        let observerBox = FPUncheckedSendable(value: observer)
        let task = Task {
            let observer = observerBox.value
            do {
                try Task.checkCancellation()
                let syncState = await apiClient.currentSyncState()
                let result = try await fetchPage(cursor: cursor, pageSize: pageSize)
                try Task.checkCancellation()

                if cursor == nil {
                    _ = cache.replaceChildren(
                        inParent: containerIdentifier.rawValue,
                        with: result.items
                    )
                } else {
                    cache.store(result.items)
                }
                let fpItems = result.items.map {
                    ImmichFileProviderItem(metadata: $0, webLinksEnabled: syncState.webLinksEnabled)
                }
                if !fpItems.isEmpty {
                    observer.didEnumerate(fpItems)
                }

                let nextPage = encodeCursor(result.nextCursor)
                observer.finishEnumerating(upTo: nextPage)
            } catch {
                let mapped = ImmichFPErrorMapper.map(error)
                Self.logger.debug("Enumeration fehlgeschlagen für \(self.containerIdentifier.rawValue, privacy: .public): \(mapped.localizedDescription, privacy: .public)")
                observer.finishEnumeratingWithError(mapped)
            }
        }
        trackTask(task)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let completionBox = FPUncheckedSendable(value: completionHandler)
        let task = Task {
            uploadCoordinator?.pruneExpired()
            let state = await apiClient.currentSyncState()
            let uploadRevision = uploadCoordinator?.stateRevision ?? 0
            let anchor = Self.makeAnchor(
                timestamp: state.timestamp,
                maxPeopleCount: state.maxPeopleCount,
                uploadEnabled: state.uploadEnabled,
                webLinksEnabled: state.webLinksEnabled,
                uploadRevision: uploadRevision
            )
            completionBox.value(anchor)
        }
        trackTask(task)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        let observerBox = FPUncheckedSendable(value: observer)
        let task = Task {
            let observer = observerBox.value
            let pruneResult = uploadCoordinator?.pruneExpired() ?? (deletedIDs: [], affectedParents: [])
            await uploadCoordinator?.settleFolderAlbumsIfDue()
            let state = await apiClient.currentSyncState()
            let uploadRevision = uploadCoordinator?.stateRevision ?? 0
            let currentAnchor = Self.makeAnchor(
                timestamp: state.timestamp,
                maxPeopleCount: state.maxPeopleCount,
                uploadEnabled: state.uploadEnabled,
                webLinksEnabled: state.webLinksEnabled,
                uploadRevision: uploadRevision
            )

            guard currentAnchor != syncAnchor else {
                observer.finishEnumeratingChanges(upTo: currentAnchor, moreComing: false)
                return
            }

            do {
                let changes = try await fetchQuickRefreshChanges(prunedUploadIDs: pruneResult.deletedIDs)
                if !changes.deletedIDs.isEmpty {
                    observer.didDeleteItems(
                        withIdentifiers: changes.deletedIDs.map { NSFileProviderItemIdentifier($0) }
                    )
                }
                if !changes.updated.isEmpty {
                    observer.didUpdate(changes.updated.map {
                        ImmichFileProviderItem(metadata: $0, webLinksEnabled: state.webLinksEnabled)
                    })
                }
                observer.finishEnumeratingChanges(upTo: currentAnchor, moreComing: false)
            } catch {
                let mapped = ImmichFPErrorMapper.map(error)
                observer.finishEnumeratingWithError(mapped)
            }
        }
        trackTask(task)
    }

    // MARK: - Seitenauflösung

    func fetchPage(cursor: String?, pageSize: Int) async throws -> (items: [ImmichProviderMetadata], nextCursor: String?) {
        let syncState = await apiClient.currentSyncState()

        if containerIdentifier == .workingSet {
            let roots = ImmichFPIdentifier.topLevelContainers(uploadEnabled: syncState.uploadEnabled).compactMap {
                ImmichProviderItemBuilder.staticMetadata(for: $0, uploadEnabled: syncState.uploadEnabled)
            }
            let uploads = uploadCoordinator?.workingSetItems() ?? []
            return (roots + uploads, nil)
        }

        guard let parsed = ImmichFPIdentifier(itemIdentifier: containerIdentifier) else {
            throw FPAPIError.notFound
        }

        if parsed.isUploadContainer {
            let items = uploadCoordinator?.activeChildren(inParent: containerIdentifier.rawValue) ?? []
            return (items, nil)
        }

        let configUpdatedAt = await apiClient.currentConfigUpdatedAt()
        let cacheKey = "\(containerIdentifier.rawValue)|\(cursor ?? "first")|\(syncState.uploadEnabled)"
        if let cached = cache.cachedContainerPage(key: cacheKey, configUpdatedAt: configUpdatedAt) {
            return cached
        }

        let result: (items: [ImmichProviderMetadata], nextCursor: String?)

        switch parsed {
        case .root:
            let roots = ImmichFPIdentifier.topLevelContainers(uploadEnabled: syncState.uploadEnabled).compactMap {
                ImmichProviderItemBuilder.staticMetadata(for: $0, uploadEnabled: syncState.uploadEnabled)
            }
            result = (roots, nil)

        case .recent:
            guard cursor == nil else { return ([], nil) }
            let response = try await apiClient.fetchRecentAssets(cursor: nil, size: 250)
            result = (deduplicateAssets(response.assets, pruneMissing: true), nil)

        case .favorites:
            guard cursor == nil else { return ([], nil) }
            let response = try await apiClient.fetchFavoriteAssets(cursor: nil, size: 500)
            result = (deduplicateAssets(response.assets, pruneMissing: true), nil)

        case .albums:
            let albums = try await apiClient.fetchAlbums()
            let metadata = ImmichProviderItemBuilder.deduplicatedAlbumMetadata(from: albums)
            result = (metadata, nil)

        case .album(let albumId):
            let detail = try await apiClient.fetchAlbumDetail(albumId: albumId)
            let metadata = deduplicateAssets(detail.assets, pruneMissing: true)
            result = (metadata, nil)

        case .people:
            let people = try await apiClient.fetchPeople()
            let maxCount = await apiClient.currentMaxPeopleCount()
            let metadata = ImmichProviderItemBuilder.deduplicatedPersonMetadata(from: people, maxCount: maxCount)
            result = (metadata, nil)

        case .person(let personId):
            guard cursor == nil else { return ([], nil) }
            let response = try await apiClient.fetchPersonAssets(personId: personId, cursor: nil, size: 500)
            result = (deduplicateAssets(response.assets, pruneMissing: true), nil)

        case .years:
            let buckets = try await apiClient.fetchTimelineBuckets()
            let years = buildYearFolders(from: buckets)
            result = (years, nil)

        case .year(let targetYear):
            let buckets = try await apiClient.fetchTimelineBuckets()
            let months = buildMonthFolders(from: buckets, year: targetYear)
            result = (months, nil)

        case .month(let yearMonth):
            let response = try await apiClient.fetchMonthAssets(yearMonth: yearMonth, cursor: cursor, size: pageSize)
            let prune = (cursor == nil && response.nextCursor == nil)
            result = (deduplicateAssets(response.assets, pruneMissing: prune), response.nextCursor)

        case .upload, .uploadFolder, .uploadReceipt, .asset:
            throw FPAPIError.notFound
        }

        cache.storeContainerPage(
            key: cacheKey,
            items: result.items,
            nextCursor: result.nextCursor,
            configUpdatedAt: configUpdatedAt
        )
        return result
    }

    private func fetchQuickRefreshChanges(
        prunedUploadIDs: [String]
    ) async throws -> (updated: [ImmichProviderMetadata], deletedIDs: [String]) {
        cache.invalidateContainerCache()
        let syncState = await apiClient.currentSyncState()

        if containerIdentifier == .workingSet {
            let roots = ImmichFPIdentifier.topLevelContainers(uploadEnabled: syncState.uploadEnabled).compactMap {
                ImmichProviderItemBuilder.staticMetadata(for: $0, uploadEnabled: syncState.uploadEnabled)
            }
            let uploads = uploadCoordinator?.workingSetItems() ?? []
            var deleted = cache.replaceChildren(
                inParent: NSFileProviderItemIdentifier.rootContainer.rawValue,
                with: roots
            )
            deleted.append(contentsOf: prunedUploadIDs)
            return (roots + uploads, Array(Set(deleted)))
        }

        if containerIdentifier == .rootContainer {
            let items = ImmichFPIdentifier.topLevelContainers(uploadEnabled: syncState.uploadEnabled).compactMap {
                ImmichProviderItemBuilder.staticMetadata(for: $0, uploadEnabled: syncState.uploadEnabled)
            }
            let removedCachedIDs = cache.replaceChildren(
                inParent: NSFileProviderItemIdentifier.rootContainer.rawValue,
                with: items
            )
            return (items, removedCachedIDs)
        }

        if let parsed = ImmichFPIdentifier(itemIdentifier: containerIdentifier), parsed.isUploadContainer {
            let active = uploadCoordinator?.activeChildren(inParent: containerIdentifier.rawValue) ?? []
            let removedCachedIDs = cache.replaceChildren(
                inParent: containerIdentifier.rawValue,
                with: active
            )
            let deleted = Array(Set(removedCachedIDs).union(prunedUploadIDs))
            return (active, deleted)
        }

        if let parsed = ImmichFPIdentifier(itemIdentifier: containerIdentifier), parsed == .people {
            let people = try await apiClient.fetchPeople()
            let maxCount = await apiClient.currentMaxPeopleCount()
            let selected = ImmichProviderItemBuilder.deduplicatedPersonMetadata(from: people, maxCount: maxCount)
            let selectedIDs = Set(selected.map(\.identifier))
            let excludedServerIDs = people
                .map { ImmichFPIdentifier.person(id: $0.id).rawValue }
                .filter { !selectedIDs.contains($0) }
            let removedCachedIDs = cache.replaceChildren(
                inParent: containerIdentifier.rawValue,
                with: selected
            )
            let deletedIDs = Array(Set(excludedServerIDs).union(removedCachedIDs))
            return (selected, deletedIDs)
        }

        let page = try await fetchPage(cursor: nil, pageSize: 250)
        let removedCachedIDs = cache.replaceChildren(
            inParent: containerIdentifier.rawValue,
            with: page.items
        )
        return (page.items, removedCachedIDs)
    }

    private func buildYearFolders(from buckets: [FPTimelineBucketDTO]) -> [ImmichProviderMetadata] {
        var countsByYear: [String: Int] = [:]
        for bucket in buckets {
            let year = String(bucket.timeBucket.prefix(4))
            guard year.count == 4, year.allSatisfy(\.isNumber) else { continue }
            countsByYear[year, default: 0] += 1
        }
        return countsByYear.keys.sorted(by: >).map { year in
            ImmichProviderItemBuilder.yearMetadata(year: year, childCount: countsByYear[year])
        }
    }

    private func buildMonthFolders(from buckets: [FPTimelineBucketDTO], year: String) -> [ImmichProviderMetadata] {
        var countsByMonth: [String: Int] = [:]
        for bucket in buckets {
            let ym = String(bucket.timeBucket.prefix(7))
            guard ym.hasPrefix("\(year)-"), ym.count == 7 else { continue }
            countsByMonth[ym, default: 0] += bucket.count
        }
        return countsByMonth.keys.sorted(by: >).map { ym in
            ImmichProviderItemBuilder.monthMetadata(yearMonth: ym, childCount: countsByMonth[ym])
        }
    }

    // MARK: - Hilfsmethoden

    private func resetUsedFilenames() {
        stateLock.lock()
        usedFilenames.removeAll()
        stateLock.unlock()
    }

    private func deduplicateAssets(_ assets: [FPAssetDTO], pruneMissing: Bool) -> [ImmichProviderMetadata] {
        let visible = assets
            .filter { $0.isTrashed != true && $0.visibility != "hidden" }
            .enumerated()
            .sorted { lhs, rhs in
                let lhsDate = ImmichProviderItemBuilder.parseISO8601(lhs.element.fileCreatedAt)
                let rhsDate = ImmichProviderItemBuilder.parseISO8601(rhs.element.fileCreatedAt)
                switch (lhsDate, rhsDate) {
                case (let l?, let r?) where l != r:
                    return l > r
                case (.none, .some):
                    return false
                case (.some, .none):
                    return true
                default:
                    if lhs.element.fileCreatedAt != rhs.element.fileCreatedAt {
                        return lhs.element.fileCreatedAt > rhs.element.fileCreatedAt
                    }
                    return lhs.offset < rhs.offset
                }
            }
            .map(\.element)

        let requests = visible.map { asset in
            ImmichFPNameRequest(
                key: asset.id,
                baseName: ImmichProviderItemBuilder.stableAssetBaseFilename(for: asset),
                isFile: true,
                firstAppearance: ImmichProviderItemBuilder.parseISO8601(asset.fileCreatedAt)
            )
        }

        stateLock.lock()
        var sessionTaken = usedFilenames
        let resolvedNames = nameStore.assignNames(
            inContainer: containerIdentifier.rawValue,
            requests: requests,
            sessionTaken: &sessionTaken,
            pruneMissing: pruneMissing
        )
        usedFilenames = sessionTaken
        stateLock.unlock()

        return visible.map { asset in
            ImmichProviderItemBuilder.assetMetadata(
                from: asset,
                parentIdentifier: containerIdentifier.rawValue,
                resolvedFilename: resolvedNames[asset.id]
            )
        }
    }

    private func decodeCursor(from page: NSFileProviderPage) -> String? {
        if page == NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage
            || page == NSFileProviderPage.initialPageSortedByName as NSFileProviderPage {
            return nil
        }
        guard let decoded = String(data: page.rawValue, encoding: .utf8), !decoded.isEmpty else {
            return nil
        }
        return decoded
    }

    private func encodeCursor(_ cursor: String?) -> NSFileProviderPage? {
        guard let cursor, !cursor.isEmpty else { return nil }
        let data = Data(cursor.utf8)
        // FileProvider-Systemlimit für Seiten-Token liegt bei 500 Bytes.
        guard data.count < 500 else { return nil }
        return NSFileProviderPage(rawValue: data)
    }

    private func trackTask(_ task: Task<Void, Never>) {
        stateLock.lock()
        if isInvalidated {
            stateLock.unlock()
            task.cancel()
            return
        }
        activeTasks.append(task)
        stateLock.unlock()
    }

    private static func makeAnchor(
        timestamp: TimeInterval,
        maxPeopleCount: Int,
        uploadEnabled: Bool,
        webLinksEnabled: Bool,
        uploadRevision: UInt64
    ) -> NSFileProviderSyncAnchor {
        let millis = Int64(timestamp * 1000)
        return NSFileProviderSyncAnchor(
            Data("v4-\(millis)-p\(maxPeopleCount)-u\(uploadEnabled ? 1 : 0)-w\(webLinksEnabled ? 1 : 0)-r\(uploadRevision)".utf8)
        )
    }
}
