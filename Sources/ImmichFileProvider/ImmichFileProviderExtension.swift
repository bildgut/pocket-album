@preconcurrency import FileProvider
import Foundation
import os

@objc(ImmichFileProviderExtension)
final class ImmichFileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderThumbnailing, @unchecked Sendable {
    static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderExtension")

    let domain: NSFileProviderDomain
    let apiClient: ImmichFileProviderAPIClient
    let cache: ImmichFileProviderMetadataCache
    let nameStore: ImmichFileProviderNameStore
    let uploadCoordinator: ImmichFileProviderUploadCoordinator

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.apiClient = .shared
        self.cache = .shared
        self.nameStore = .shared
        let managerDomainBox = FPUncheckedSendable(value: domain)
        self.uploadCoordinator = ImmichFileProviderUploadCoordinator(
            uploader: ImmichFileProviderAPIClient.shared,
            cache: ImmichFileProviderMetadataCache.shared,
            signalContainer: { identifier in
                guard let manager = NSFileProviderManager(for: managerDomainBox.value) else { return }
                try? await manager.signalEnumerator(for: identifier)
            }
        )
        super.init()
    }

    func invalidate() {
        // Keine langlebigen File-Handles im Extension-Objekt.
    }

    // MARK: - Item-Lookup

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        guard let parsed = ImmichFPIdentifier(itemIdentifier: identifier) else {
            completionHandler(nil, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue))
            return Progress()
        }

        switch parsed {
        case .recent, .favorites, .albums, .people, .years:
            if let staticMeta = ImmichProviderItemBuilder.staticMetadata(for: parsed) {
                completionHandler(ImmichFileProviderItem(metadata: staticMeta, webLinksEnabled: false), nil)
                return Progress()
            }
        default:
            break
        }

        let progress = Progress(totalUnitCount: 1)
        let guardOnce = OnceGate()
        let completionBox = FPUncheckedSendable(value: completionHandler)

        let task = Task {
            do {
                let syncState = await apiClient.currentSyncState()
                if parsed == .root,
                   let rootMeta = ImmichProviderItemBuilder.staticMetadata(for: .root, uploadEnabled: syncState.uploadEnabled) {
                    guardOnce.run {
                        progress.completedUnitCount = 1
                        completionBox.value(ImmichFileProviderItem(metadata: rootMeta, webLinksEnabled: syncState.webLinksEnabled), nil)
                    }
                    return
                }
                if parsed == .upload {
                    guard syncState.uploadEnabled,
                          let uploadMeta = ImmichProviderItemBuilder.staticMetadata(for: .upload, uploadEnabled: true) else {
                        throw FPAPIError.notFound
                    }
                    guardOnce.run {
                        progress.completedUnitCount = 1
                        completionBox.value(ImmichFileProviderItem(metadata: uploadMeta, webLinksEnabled: syncState.webLinksEnabled), nil)
                    }
                    return
                }
                if let uploadMeta = uploadCoordinator.itemMetadata(for: parsed) {
                    guardOnce.run {
                        progress.completedUnitCount = 1
                        completionBox.value(ImmichFileProviderItem(metadata: uploadMeta, webLinksEnabled: syncState.webLinksEnabled), nil)
                    }
                    return
                }
                if let cached = cache.item(for: identifier.rawValue) {
                    guardOnce.run {
                        progress.completedUnitCount = 1
                        completionBox.value(ImmichFileProviderItem(metadata: cached, webLinksEnabled: syncState.webLinksEnabled), nil)
                    }
                    return
                }
                let metadata = try await resolveMetadata(
                    for: parsed,
                    rawIdentifier: identifier.rawValue,
                    uploadEnabled: syncState.uploadEnabled
                )
                cache.store(metadata)
                guardOnce.run {
                    progress.completedUnitCount = 1
                    completionBox.value(ImmichFileProviderItem(metadata: metadata, webLinksEnabled: syncState.webLinksEnabled), nil)
                }
            } catch {
                let mapped = ImmichFPErrorMapper.map(error)
                guardOnce.run {
                    completionBox.value(nil, mapped)
                }
            }
        }

        progress.cancellationHandler = {
            task.cancel()
            guardOnce.run {
                completionBox.value(nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            }
        }

        return progress
    }

    private func resolveMetadata(
        for parsed: ImmichFPIdentifier,
        rawIdentifier: String,
        uploadEnabled: Bool
    ) async throws -> ImmichProviderMetadata {
        switch parsed {
        case .year(let year):
            return ImmichProviderItemBuilder.yearMetadata(year: year)
        case .month(let yearMonth):
            return ImmichProviderItemBuilder.monthMetadata(yearMonth: yearMonth)
        case .album(let albumId):
            let detail = try await apiClient.fetchAlbumDetail(albumId: albumId)
            let safeName = ImmichProviderItemBuilder.sanitizeFilename(detail.albumName, fallback: "Album \(albumId.prefix(6))")
            return ImmichProviderMetadata(
                identifier: rawIdentifier,
                parentIdentifier: ImmichFPIdentifier.albumsRaw,
                assetId: nil,
                filename: safeName,
                isFolder: true,
                isVideo: false,
                fileSize: nil,
                creationDate: nil,
                modificationDate: nil,
                childCount: detail.assetCount,
                versionTag: "album-\(detail.assetCount ?? 0)-\(safeName)"
            )
        case .person:
            let people = try await apiClient.fetchPeople()
            let maxCount = await apiClient.currentMaxPeopleCount()
            let all = ImmichProviderItemBuilder.deduplicatedPersonMetadata(from: people, maxCount: maxCount)
            guard let matched = all.first(where: { $0.identifier == rawIdentifier }) else {
                throw FPAPIError.notFound
            }
            return matched
        case .asset(let parentRawValue, let assetId):
            let asset = try await apiClient.fetchAssetDetail(assetId: assetId)
            let resolved = nameStore.assignedName(inContainer: parentRawValue, key: assetId)
                ?? ImmichProviderItemBuilder.stableAssetBaseFilename(for: asset)
            return ImmichProviderItemBuilder.assetMetadata(
                from: asset,
                parentIdentifier: parentRawValue,
                resolvedFilename: resolved
            )
        case .uploadFolder, .uploadReceipt:
            if let meta = uploadCoordinator.itemMetadata(for: parsed) {
                return meta
            }
            throw FPAPIError.notFound
        case .upload:
            if uploadEnabled, let meta = ImmichProviderItemBuilder.staticMetadata(for: .upload, uploadEnabled: true) {
                return meta
            }
            throw FPAPIError.notFound
        case .root, .recent, .favorites, .albums, .people, .years:
            if let meta = ImmichProviderItemBuilder.staticMetadata(for: parsed, uploadEnabled: uploadEnabled) {
                return meta
            }
            throw FPAPIError.notFound
        }
    }

    // MARK: - Enumeration

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .trashContainer {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        }
        return ImmichFileProviderEnumerator(
            containerIdentifier: containerItemIdentifier,
            apiClient: apiClient,
            cache: cache,
            nameStore: nameStore,
            uploadCoordinator: uploadCoordinator
        )
    }

    // MARK: - Original-Download (Materialisierung on-demand)

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let parsed = ImmichFPIdentifier(itemIdentifier: itemIdentifier)
        let resolvedPair: (parentRaw: String, assetId: String)?
        switch parsed {
        case .asset(let parentRaw, let assetId):
            resolvedPair = (parentRaw, assetId)
        case .uploadReceipt(let parentRaw, let receiptId):
            let assetId = uploadCoordinator.itemMetadata(for: .uploadReceipt(parentRawValue: parentRaw, receiptId: receiptId))?.assetId
                ?? cache.item(for: itemIdentifier.rawValue)?.assetId
                ?? receiptId
            resolvedPair = (parentRaw, assetId)
        default:
            resolvedPair = nil
        }

        guard let (parentRaw, assetId) = resolvedPair else {
            completionHandler(nil, nil, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue))
            return Progress()
        }

        let progress = Progress(totalUnitCount: 100)
        let guardOnce = OnceGate()
        let completionBox = FPUncheckedSendable(value: completionHandler)

        let task = Task {
            do {
                let syncState = await apiClient.currentSyncState()
                let manager = NSFileProviderManager(for: domain)
                let baseTempDir = (try? manager?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
                let ext = cache.item(for: itemIdentifier.rawValue)
                    .map { ($0.filename as NSString).pathExtension }
                    .flatMap { $0.isEmpty ? nil : $0 } ?? "bin"
                let tempFileURL = baseTempDir.appendingPathComponent("immich-\(UUID().uuidString).\(ext)")

                let bytesDownloaded = try await apiClient.downloadOriginal(assetId: assetId, to: tempFileURL)
                try Task.checkCancellation()

                let baseMetadata: ImmichProviderMetadata
                if let cached = cache.item(for: itemIdentifier.rawValue) {
                    baseMetadata = cached
                } else if let parsed, let receipt = uploadCoordinator.itemMetadata(for: parsed) {
                    baseMetadata = receipt
                } else {
                    let asset = try await apiClient.fetchAssetDetail(assetId: assetId)
                    baseMetadata = ImmichProviderItemBuilder.assetMetadata(from: asset, parentIdentifier: parentRaw)
                }

                let updatedMetadata = ImmichProviderMetadata(
                    identifier: baseMetadata.identifier,
                    parentIdentifier: baseMetadata.parentIdentifier,
                    assetId: baseMetadata.assetId,
                    filename: baseMetadata.filename,
                    isFolder: false,
                    isVideo: baseMetadata.isVideo,
                    fileSize: bytesDownloaded > 0 ? bytesDownloaded : baseMetadata.fileSize,
                    creationDate: baseMetadata.creationDate,
                    modificationDate: baseMetadata.modificationDate,
                    childCount: nil,
                    versionTag: baseMetadata.versionTag
                )
                cache.store(updatedMetadata)

                guardOnce.run {
                    progress.completedUnitCount = 100
                    completionBox.value(
                        tempFileURL,
                        ImmichFileProviderItem(metadata: updatedMetadata, webLinksEnabled: syncState.webLinksEnabled),
                        nil
                    )
                }
            } catch {
                let mapped = ImmichFPErrorMapper.map(error)
                Self.logger.error("fetchContents fehlgeschlagen für \(assetId, privacy: .public): \(mapped.localizedDescription, privacy: .public)")
                guardOnce.run {
                    completionBox.value(nil, nil, mapped)
                }
            }
        }

        progress.cancellationHandler = {
            task.cancel()
            guardOnce.run {
                completionBox.value(nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            }
        }

        return progress
    }

    // MARK: - Thumbnails

    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(itemIdentifiers.count, 1)))
        let guardOnce = OnceGate()
        let usePreview = max(size.width, size.height) > 768
        let perThumbBox = FPUncheckedSendable(value: perThumbnailCompletionHandler)
        let completionBox = FPUncheckedSendable(value: completionHandler)

        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                let maxConcurrent = 16
                var nextIndex = 0

                func enqueue(_ identifier: NSFileProviderItemIdentifier) {
                    group.addTask {
                        guard case .asset(_, let assetId) = ImmichFPIdentifier(itemIdentifier: identifier) else {
                            perThumbBox.value(identifier, nil, nil)
                            return
                        }
                        do {
                            try Task.checkCancellation()
                            let data = try await self.apiClient.fetchThumbnailData(assetId: assetId, preview: usePreview)
                            perThumbBox.value(identifier, data, nil)
                        } catch is CancellationError {
                            perThumbBox.value(
                                identifier,
                                nil,
                                NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
                            )
                        } catch {
                            perThumbBox.value(identifier, nil, ImmichFPErrorMapper.map(error))
                        }
                    }
                }

                while nextIndex < min(maxConcurrent, itemIdentifiers.count) {
                    enqueue(itemIdentifiers[nextIndex])
                    nextIndex += 1
                }

                while await group.next() != nil {
                    progress.completedUnitCount += 1
                    if nextIndex < itemIdentifiers.count && !Task.isCancelled {
                        enqueue(itemIdentifiers[nextIndex])
                        nextIndex += 1
                    }
                }
            }

            guardOnce.run {
                completionBox.value(Task.isCancelled ? NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError) : nil)
            }
        }

        progress.cancellationHandler = {
            task.cancel()
            guardOnce.run {
                completionBox.value(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            }
        }

        return progress
    }

    // MARK: - Uploads & Reimport-Handhabung

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        if itemTemplate.filename == ".DS_Store" {
            completionHandler(nil, [], false, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.excludedFromSync.rawValue))
            return Progress()
        }

        let progress = Progress(totalUnitCount: 1)
        let guardOnce = OnceGate()
        let apiClient = self.apiClient
        let cache = self.cache
        let nameStore = self.nameStore
        let uploadCoordinator = self.uploadCoordinator
        let itemTemplateBox = FPUncheckedSendable(value: itemTemplate)
        let completionBox = FPUncheckedSendable(value: completionHandler)

        let task = Task {
            do {
                let syncState = await apiClient.currentSyncState()
                let metadata = try await uploadCoordinator.createItem(
                    basedOn: itemTemplateBox.value,
                    contents: url,
                    options: options,
                    existingChildrenProvider: { parentRaw in
                        let enumerator = ImmichFileProviderEnumerator(
                            containerIdentifier: NSFileProviderItemIdentifier(parentRaw),
                            apiClient: apiClient,
                            cache: cache,
                            nameStore: nameStore,
                            uploadCoordinator: uploadCoordinator
                        )
                        return try await enumerator.fetchPage(cursor: nil, pageSize: 500).items
                    }
                )
                guardOnce.run {
                    progress.completedUnitCount = 1
                    completionBox.value(
                        ImmichFileProviderItem(metadata: metadata, webLinksEnabled: syncState.webLinksEnabled),
                        [],
                        false,
                        nil
                    )
                }
            } catch {
                let mapped = ImmichFPErrorMapper.map(error)
                guardOnce.run {
                    completionBox.value(nil, [], false, mapped)
                }
            }
        }

        progress.cancellationHandler = {
            task.cancel()
            guardOnce.run {
                completionBox.value(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            }
        }
        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let guardOnce = OnceGate()
        let itemBox = FPUncheckedSendable(value: item)
        let completionBox = FPUncheckedSendable(value: completionHandler)

        let task = Task {
            do {
                let syncState = await apiClient.currentSyncState()
                let current = try uploadCoordinator.modifyItem(
                    itemBox.value,
                    changedFields: changedFields,
                    uploadEnabled: syncState.uploadEnabled
                )
                guardOnce.run {
                    progress.completedUnitCount = 1
                    completionBox.value(
                        ImmichFileProviderItem(metadata: current, webLinksEnabled: syncState.webLinksEnabled),
                        [],
                        false,
                        nil
                    )
                }
            } catch {
                let mapped = ImmichFPErrorMapper.map(error)
                guardOnce.run {
                    completionBox.value(nil, [], false, mapped)
                }
            }
        }

        progress.cancellationHandler = {
            task.cancel()
            guardOnce.run {
                completionBox.value(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            }
        }
        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        do {
            try uploadCoordinator.deleteItem(identifier: identifier)
            completionHandler(nil)
        } catch {
            completionHandler(ImmichFPErrorMapper.map(error))
        }
        return Progress()
    }
}

// MARK: - Einmalige Completion-Sicherung

private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didRun = false

    func run(_ body: () -> Void) {
        lock.lock()
        let shouldRun = !didRun
        didRun = true
        lock.unlock()
        if shouldRun {
            body()
        }
    }
}
