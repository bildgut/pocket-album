import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers
import os

enum FPBulkUploadCheckOutcome: Equatable, Sendable {
    case accept
    case duplicate(assetId: String, isTrashed: Bool)
    case rejected(reason: String)
}

protocol ImmichFileProviderUploading: Sendable {
    func currentConfig() async -> FileProviderSharedConfig?
    func fetchMediaTypes() async -> FPMediaTypes
    func bulkUploadCheck(checksumHex: String) async throws -> FPBulkUploadCheckOutcome
    func restoreFromTrash(assetIds: [String]) async throws
    func uploadAsset(
        fileURL: URL,
        filename: String,
        checksumHex: String,
        createdAt: Date,
        modifiedAt: Date
    ) async throws -> String
    func fetchAlbumNames() async throws -> [String]
    func createAlbum(name: String, assetIds: [String]) async throws -> String
    func addAssetsToAlbum(albumId: String, assetIds: [String]) async throws
}

/// Koordiniert `createItem`, `modifyItem`, `deleteItem`, 10-Sekunden-Quittungen
/// sowie optionale Ordner-zu-Album-Erstellung nach 5 Sekunden Ruhephase.
final class ImmichFileProviderUploadCoordinator: @unchecked Sendable {
    static let allowedUploadMetadataFields: NSFileProviderItemFields = [
        .contentModificationDate,
        .creationDate,
        .extendedAttributes,
        .tagData,
        .lastUsedDate,
        .favoriteRank,
        .fileSystemFlags,
    ]

    private struct UploadFolderRecord: Codable, Equatable {
        let relativePath: String
        let parentRawValue: String
        let name: String
        let createdAt: Date
        var lastActivity: Date
        var uploadedAssetIds: [String]
        var albumId: String?
        var addedCount: Int
        var hasFailure: Bool
    }

    private struct UploadReceiptRecord: Codable, Equatable {
        let identifier: String
        let parentRawValue: String
        let receiptId: String
        let assetId: String
        let filename: String
        let fileSize: Int64?
        let createdAt: Date
        let modificationDate: Date
        let expiresAt: Date
    }

    private struct PersistedState: Codable {
        var revision: UInt64
        var folders: [UploadFolderRecord]
        var receipts: [UploadReceiptRecord]
    }

    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderUpload")

    private let uploader: any ImmichFileProviderUploading
    private let cache: ImmichFileProviderMetadataCache
    private let stateFileURL: URL?
    private let receiptLifetime: TimeInterval
    private let folderSettleDelay: TimeInterval
    private let folderDepartureDelay: TimeInterval
    private let signalContainer: @Sendable (NSFileProviderItemIdentifier) async -> Void
    private let nowProvider: @Sendable () -> Date

    private let lock = NSLock()
    private var revision: UInt64 = 1
    private var folders: [String: UploadFolderRecord] = [:]
    private var receipts: [String: UploadReceiptRecord] = [:]
    private var inFlightByTopFolder: [String: Int] = [:]
    private var settleTasks: [String: Task<Void, Never>] = [:]

    init(
        uploader: any ImmichFileProviderUploading,
        cache: ImmichFileProviderMetadataCache = .shared,
        stateDirectoryURL: URL? = FileProviderSharedConfigStore.containerURL(),
        receiptLifetime: TimeInterval = 10,
        folderSettleDelay: TimeInterval = 5,
        folderDepartureDelay: TimeInterval = 15,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        signalContainer: @escaping @Sendable (NSFileProviderItemIdentifier) async -> Void = { _ in }
    ) {
        self.uploader = uploader
        self.cache = cache
        self.stateFileURL = stateDirectoryURL?.appendingPathComponent(
            FileProviderSharedConfigStore.uploadStateFileName,
            isDirectory: false
        )
        self.receiptLifetime = receiptLifetime
        self.folderSettleDelay = folderSettleDelay
        self.folderDepartureDelay = folderDepartureDelay
        self.nowProvider = nowProvider
        self.signalContainer = signalContainer
        loadState()
    }

    var stateRevision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    // MARK: - Aktive Upload-Elemente für Item-Lookup & Enumeration

    func itemMetadata(for identifier: ImmichFPIdentifier) -> ImmichProviderMetadata? {
        let now = nowProvider()
        _ = pruneExpired(now: now)

        lock.lock()
        defer { lock.unlock() }
        switch identifier {
        case .uploadFolder(let relativePath):
            guard let record = folders[relativePath] else { return nil }
            return metadata(for: record)
        case .uploadReceipt:
            guard let record = receipts[identifier.rawValue], record.expiresAt > now else { return nil }
            return metadata(for: record)
        default:
            return nil
        }
    }

    func activeChildren(inParent parentRawValue: String) -> [ImmichProviderMetadata] {
        let now = nowProvider()
        _ = pruneExpired(now: now)

        lock.lock()
        defer { lock.unlock() }
        var result: [ImmichProviderMetadata] = []
        for record in folders.values where record.parentRawValue == parentRawValue {
            result.append(metadata(for: record))
        }
        for record in receipts.values where record.parentRawValue == parentRawValue && record.expiresAt > now {
            result.append(metadata(for: record))
        }
        return result.sorted { $0.filename.localizedCaseInsensitiveCompare($1.filename) == .orderedAscending }
    }

    func workingSetItems() -> [ImmichProviderMetadata] {
        let now = nowProvider()
        _ = pruneExpired(now: now)

        lock.lock()
        defer { lock.unlock() }
        var result: [ImmichProviderMetadata] = folders.values.map { metadata(for: $0) }
        result.append(contentsOf: receipts.values.filter { $0.expiresAt > now }.map { metadata(for: $0) })
        return result
    }

    @discardableResult
    func pruneExpired(now: Date? = nil) -> (deletedIDs: [String], affectedParents: Set<String>) {
        let current = now ?? nowProvider()
        lock.lock()

        var deletedIDs: [String] = []
        var affectedParents = Set<String>()
        var changed = false

        let expiredReceiptKeys = receipts.values
            .filter { $0.expiresAt <= current }
            .map(\.identifier)
        for key in expiredReceiptKeys {
            if let removed = receipts.removeValue(forKey: key) {
                deletedIDs.append(removed.identifier)
                affectedParents.insert(removed.parentRawValue)
                changed = true
            }
        }

        // Leere, abgeschlossene Upload-Ordner von unten nach oben abräumen.
        while true {
            let activeReceiptParents = Set(receipts.values.map(\.parentRawValue))
            let activeChildParents = Set(folders.values.map(\.parentRawValue))
            let removablePaths = folders.values.filter { record in
                let folderRaw = ImmichFPIdentifier.uploadFolder(relativePath: record.relativePath).rawValue
                let top = topFolderName(forRelativePath: record.relativePath)
                let isBusy = (inFlightByTopFolder[top] ?? 0) > 0
                let hasPendingAlbums = record.uploadedAssetIds.count > record.addedCount
                let age = current.timeIntervalSince(record.lastActivity)
                return !record.hasFailure
                    && !isBusy
                    && !hasPendingAlbums
                    && age >= folderDepartureDelay
                    && !activeReceiptParents.contains(folderRaw)
                    && !activeChildParents.contains(folderRaw)
            }.map(\.relativePath)

            if removablePaths.isEmpty {
                break
            }
            for path in removablePaths {
                if let removed = folders.removeValue(forKey: path) {
                    deletedIDs.append(ImmichFPIdentifier.uploadFolder(relativePath: removed.relativePath).rawValue)
                    affectedParents.insert(removed.parentRawValue)
                    changed = true
                }
            }
        }

        var snapshot: PersistedState?
        if changed {
            revision &+= 1
            snapshot = makePersistedStateLocked()
        }
        lock.unlock()

        if !deletedIDs.isEmpty {
            cache.remove(deletedIDs)
        }
        if let snapshot {
            saveState(snapshot)
        }
        return (deletedIDs, affectedParents)
    }

    // MARK: - createItem / modifyItem / deleteItem

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions,
        existingChildrenProvider: @Sendable (String) async throws -> [ImmichProviderMetadata]
    ) async throws -> ImmichProviderMetadata {
        let filename = itemTemplate.filename
        if filename == ".DS_Store" {
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.excludedFromSync.rawValue)
        }

        let parentRaw = itemTemplate.parentItemIdentifier.rawValue
        if options.contains(.mayAlreadyExist) {
            let targetKey = ImmichFileProviderNameStore.clashKey(filename)
            let localChildren = activeChildren(inParent: parentRaw)
            if let existingLocal = localChildren.first(where: {
                ImmichFileProviderNameStore.clashKey($0.filename) == targetKey
            }) {
                return existingLocal
            }
            let cachedChildren = cache.children(inParent: parentRaw)
            if let existingCached = cachedChildren.first(where: {
                ImmichFileProviderNameStore.clashKey($0.filename) == targetKey
            }) {
                return existingCached
            }
            let listedChildren = try await existingChildrenProvider(parentRaw)
            if let existingListed = listedChildren.first(where: {
                ImmichFileProviderNameStore.clashKey($0.filename) == targetKey
            }) {
                return existingListed
            }
        }

        guard let config = await uploader.currentConfig(),
              (!config.apiKey.isEmpty || !(config.sessionToken ?? "").isEmpty) else {
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue)
        }
        guard config.uploadEnabled == true else {
            throw Self.refusalError("Der Upload-Ordner ist in den Einstellungen deaktiviert.")
        }

        guard let parentID = ImmichFPIdentifier(rawValue: parentRaw), parentID.isUploadContainer else {
            throw Self.refusalError("Neue Dateien können nur im Ordner „Upload“ abgelegt werden.")
        }

        let contentType = itemTemplate.contentType ?? nil
        let isFolder = contentType?.conforms(to: .folder) ?? false
        let isSymLinkOrAlias = contentType.map {
            $0.conforms(to: .symbolicLink) || $0.conforms(to: .aliasFile)
        } ?? false
        if isSymLinkOrAlias {
            throw Self.refusalError("Nur Fotos, Videos und Ordner können hochgeladen werden; Verknüpfungen sind ausgeschlossen.")
        }
        if let url, Self.isSymbolicLinkOrAliasOnDisk(url) {
            throw Self.refusalError("Nur Fotos, Videos und Ordner können hochgeladen werden; Verknüpfungen sind ausgeschlossen.")
        }

        if isFolder {
            return try createUploadFolder(name: filename, parentID: parentID, template: itemTemplate)
        }

        guard let fileURL = url else {
            throw Self.refusalError("Die Datei konnte für den Upload nicht gelesen werden.")
        }

        let mediaTypes = await uploader.fetchMediaTypes()
        guard ImmichFileProviderUploadValidator.admission(for: filename, mediaTypes: mediaTypes) == .upload else {
            markParentFailureIfNeeded(parentID)
            throw Self.refusalError("„\(filename)“ ist kein unterstütztes Foto- oder Videoformat.")
        }

        let completeness: FPFileCompleteness
        do {
            completeness = try ImmichFileProviderUploadValidator.completeness(ofFileAt: fileURL)
        } catch {
            markParentFailureIfNeeded(parentID)
            throw Self.refusalError("„\(filename)“ konnte nicht gelesen werden: \(error.localizedDescription)")
        }
        if completeness == .truncated {
            markParentFailureIfNeeded(parentID)
            throw Self.refusalError("„\(filename)“ ist unvollständig und wird nicht hochgeladen.")
        }

        let topFolder: String? = switch parentID {
        case .uploadFolder(let relPath):
            topFolderName(forRelativePath: relPath)
        default:
            nil
        }
        incrementInFlight(topFolder: topFolder)
        defer { decrementInFlight(topFolder: topFolder) }

        touchUploadFolderIfNeeded(parentID)

        let sha1Hex: String
        do {
            sha1Hex = try Self.computeSHA1Hex(ofFileAt: fileURL)
        } catch {
            markParentFailureIfNeeded(parentID)
            throw Self.refusalError("Prüfsumme für „\(filename)“ fehlgeschlagen: \(error.localizedDescription)")
        }

        let createdAt = (itemTemplate.creationDate ?? nil)
            ?? (itemTemplate.contentModificationDate ?? nil)
            ?? nowProvider()
        let modifiedAt = (itemTemplate.contentModificationDate ?? nil) ?? createdAt
        let fileSize = Self.fileSize(at: fileURL)

        let assetId: String
        do {
            let check = try await uploader.bulkUploadCheck(checksumHex: sha1Hex)
            switch check {
            case .accept:
                assetId = try await uploader.uploadAsset(
                    fileURL: fileURL,
                    filename: filename,
                    checksumHex: sha1Hex,
                    createdAt: createdAt,
                    modifiedAt: modifiedAt
                )
            case .duplicate(let existingId, let isTrashed):
                if isTrashed {
                    try await uploader.restoreFromTrash(assetIds: [existingId])
                }
                assetId = existingId
            case .rejected(let reason):
                markParentFailureIfNeeded(parentID)
                throw Self.refusalError("Immich hat „\(filename)“ abgelehnt (\(reason)).")
            }
        } catch {
            markParentFailureIfNeeded(parentID)
            throw error
        }

        let receipt = recordUploadedReceipt(
            parentID: parentID,
            assetId: assetId,
            filename: filename,
            fileSize: fileSize,
            createdAt: createdAt,
            modifiedAt: modifiedAt
        )
        let receiptMetadata = metadata(for: receipt)
        cache.store(receiptMetadata)

        scheduleReceiptCleanup(parentRawValue: parentID.rawValue)
        if let topFolder, config.uploadFoldersAsAlbums == true {
            scheduleFolderSettle(topFolder: topFolder)
        }
        return receiptMetadata
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        changedFields: NSFileProviderItemFields,
        uploadEnabled: Bool
    ) throws -> ImmichProviderMetadata {
        guard let parsed = ImmichFPIdentifier(itemIdentifier: item.itemIdentifier),
              parsed.isUploadContainer,
              changedFields.subtracting(Self.allowedUploadMetadataFields).isEmpty else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        }

        switch parsed {
        case .upload:
            guard let meta = ImmichProviderItemBuilder.staticMetadata(for: .upload, uploadEnabled: uploadEnabled) else {
                throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue)
            }
            return meta
        case .uploadFolder(let relativePath):
            if let existing = itemMetadata(for: .uploadFolder(relativePath: relativePath)) {
                return existing
            }
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue)
        default:
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        }
    }

    @discardableResult
    func deleteItem(identifier: NSFileProviderItemIdentifier) throws -> [String] {
        guard case .uploadFolder(let targetPath) = ImmichFPIdentifier(itemIdentifier: identifier) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        }

        lock.lock()
        let prefix = targetPath + "/"
        let matchingPaths = folders.keys.filter { $0 == targetPath || $0.hasPrefix(prefix) }
        guard !matchingPaths.isEmpty else {
            lock.unlock()
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue)
        }

        var deletedIDs: [String] = []
        for path in matchingPaths {
            folders.removeValue(forKey: path)
            deletedIDs.append(ImmichFPIdentifier.uploadFolder(relativePath: path).rawValue)
        }
        let matchingFolderRaws = Set(deletedIDs)
        let orphanedReceipts = receipts.values
            .filter { matchingFolderRaws.contains($0.parentRawValue) }
            .map(\.identifier)
        for id in orphanedReceipts {
            receipts.removeValue(forKey: id)
            deletedIDs.append(id)
        }

        revision &+= 1
        let snapshot = makePersistedStateLocked()
        lock.unlock()

        cache.remove(deletedIDs)
        saveState(snapshot)
        return deletedIDs
    }

    // MARK: - Ordner-zu-Album nach 5s Ruhephase

    private func pendingAlbumWork(topFolder: String?, force: Bool, now: Date) -> [UploadFolderRecord] {
        lock.lock()
        defer { lock.unlock() }
        return folders.values.filter { record in
            let recordTop = topFolderName(forRelativePath: record.relativePath)
            if let topFolder, recordTop != topFolder {
                return false
            }
            guard (inFlightByTopFolder[recordTop] ?? 0) == 0 else { return false }
            guard record.uploadedAssetIds.count > record.addedCount else { return false }
            return force || now.timeIntervalSince(record.lastActivity) >= folderSettleDelay
        }.sorted { $0.relativePath < $1.relativePath }
    }

    func settleFolderAlbumsIfDue(topFolder: String? = nil, force: Bool = false) async {
        guard let config = await uploader.currentConfig(),
              config.uploadFoldersAsAlbums == true else {
            return
        }

        let now = nowProvider()
        let workItems = pendingAlbumWork(topFolder: topFolder, force: force, now: now)

        guard !workItems.isEmpty else { return }

        var existingNames: Set<String>?
        for record in workItems {
            let delta = Array(record.uploadedAssetIds.dropFirst(record.addedCount))
            guard !delta.isEmpty else { continue }

            do {
                if let existingAlbumId = record.albumId {
                    try await uploader.addAssetsToAlbum(albumId: existingAlbumId, assetIds: delta)
                    updateAlbumProgress(
                        relativePath: record.relativePath,
                        albumId: existingAlbumId,
                        addedCount: record.uploadedAssetIds.count
                    )
                } else {
                    if existingNames == nil {
                        let names = (try? await uploader.fetchAlbumNames()) ?? []
                        existingNames = Set(names.map { ImmichFileProviderNameStore.clashKey($0) })
                    }
                    let baseName = record.relativePath
                        .split(separator: "/")
                        .map(String.init)
                        .joined(separator: " › ")
                    var taken = existingNames ?? Set<String>()
                    let albumName = Self.uniqueAlbumName(base: baseName, takenClashKeys: &taken, date: now)
                    existingNames = taken
                    let newAlbumId = try await uploader.createAlbum(name: albumName, assetIds: delta)
                    updateAlbumProgress(
                        relativePath: record.relativePath,
                        albumId: newAlbumId,
                        addedCount: record.uploadedAssetIds.count
                    )
                }
            } catch {
                Self.logger.error("Ordner-Album für \(record.relativePath, privacy: .public) fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Hilfsmethoden

    static func computeSHA1Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while true {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func uniqueAlbumName(base: String, takenClashKeys: inout Set<String>, date: Date) -> String {
        let baseKey = ImmichFileProviderNameStore.clashKey(base)
        if takenClashKeys.insert(baseKey).inserted {
            return base
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let dated = "\(base) - \(formatter.string(from: date))"
        if takenClashKeys.insert(ImmichFileProviderNameStore.clashKey(dated)).inserted {
            return dated
        }
        var counter = 2
        while true {
            let candidate = "\(dated) (\(counter))"
            if takenClashKeys.insert(ImmichFileProviderNameStore.clashKey(candidate)).inserted {
                return candidate
            }
            counter += 1
        }
    }

    private func createUploadFolder(
        name: String,
        parentID: ImmichFPIdentifier,
        template: NSFileProviderItem
    ) throws -> ImmichProviderMetadata {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else {
            markParentFailureIfNeeded(parentID)
            throw Self.refusalError("Versteckte oder ungültige Ordnernamen werden nicht hochgeladen.")
        }

        let relativePath: String
        switch parentID {
        case .upload:
            relativePath = name
        case .uploadFolder(let parentPath):
            relativePath = "\(parentPath)/\(name)"
        default:
            throw Self.refusalError("Ordner können nur unter „Upload“ angelegt werden.")
        }

        let now = nowProvider()
        let createdAt = (template.creationDate ?? nil) ?? now
        lock.lock()
        var record = folders[relativePath] ?? UploadFolderRecord(
            relativePath: relativePath,
            parentRawValue: parentID.rawValue,
            name: name,
            createdAt: createdAt,
            lastActivity: now,
            uploadedAssetIds: [],
            albumId: nil,
            addedCount: 0,
            hasFailure: false
        )
        record.lastActivity = now
        folders[relativePath] = record
        revision &+= 1
        let snapshot = makePersistedStateLocked()
        let meta = metadata(for: record)
        lock.unlock()

        cache.store(meta)
        saveState(snapshot)
        return meta
    }

    private func recordUploadedReceipt(
        parentID: ImmichFPIdentifier,
        assetId: String,
        filename: String,
        fileSize: Int64?,
        createdAt: Date,
        modifiedAt: Date
    ) -> UploadReceiptRecord {
        let now = nowProvider()
        let receiptId = assetId
        let identifier = ImmichFPIdentifier.uploadReceipt(
            parentRawValue: parentID.rawValue,
            receiptId: receiptId
        ).rawValue

        let receipt = UploadReceiptRecord(
            identifier: identifier,
            parentRawValue: parentID.rawValue,
            receiptId: receiptId,
            assetId: assetId,
            filename: filename,
            fileSize: fileSize,
            createdAt: createdAt,
            modificationDate: modifiedAt,
            expiresAt: now.addingTimeInterval(receiptLifetime)
        )

        lock.lock()
        receipts[identifier] = receipt
        if case .uploadFolder(let relPath) = parentID, var folder = folders[relPath] {
            folder.lastActivity = now
            if !folder.uploadedAssetIds.contains(assetId) {
                folder.uploadedAssetIds.append(assetId)
            }
            folders[relPath] = folder
        }
        revision &+= 1
        let snapshot = makePersistedStateLocked()
        lock.unlock()

        saveState(snapshot)
        return receipt
    }

    private func touchUploadFolderIfNeeded(_ parentID: ImmichFPIdentifier) {
        guard case .uploadFolder(let relPath) = parentID else { return }
        let now = nowProvider()
        lock.lock()
        if var folder = folders[relPath] {
            folder.lastActivity = now
            folders[relPath] = folder
        }
        lock.unlock()
    }

    private func markParentFailureIfNeeded(_ parentID: ImmichFPIdentifier) {
        guard case .uploadFolder(let relPath) = parentID else { return }
        lock.lock()
        if var folder = folders[relPath] {
            folder.hasFailure = true
            folder.lastActivity = nowProvider()
            folders[relPath] = folder
            let snapshot = makePersistedStateLocked()
            lock.unlock()
            saveState(snapshot)
            return
        }
        lock.unlock()
    }

    private func updateAlbumProgress(relativePath: String, albumId: String, addedCount: Int) {
        lock.lock()
        if var record = folders[relativePath] {
            record.albumId = albumId
            record.addedCount = max(record.addedCount, addedCount)
            folders[relativePath] = record
            revision &+= 1
            let snapshot = makePersistedStateLocked()
            lock.unlock()
            saveState(snapshot)
            return
        }
        lock.unlock()
    }

    private func incrementInFlight(topFolder: String?) {
        guard let topFolder else { return }
        lock.lock()
        inFlightByTopFolder[topFolder, default: 0] += 1
        lock.unlock()
    }

    private func decrementInFlight(topFolder: String?) {
        guard let topFolder else { return }
        lock.lock()
        let count = inFlightByTopFolder[topFolder, default: 0]
        if count <= 1 {
            inFlightByTopFolder.removeValue(forKey: topFolder)
        } else {
            inFlightByTopFolder[topFolder] = count - 1
        }
        lock.unlock()
    }

    private func scheduleReceiptCleanup(parentRawValue: String) {
        let delay = max(receiptLifetime, 0.05) + 0.1
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            let result = self.pruneExpired()
            if !result.deletedIDs.isEmpty {
                await self.signalContainer(.workingSet)
                await self.signalContainer(NSFileProviderItemIdentifier(parentRawValue))
                for parent in result.affectedParents where parent != parentRawValue {
                    await self.signalContainer(NSFileProviderItemIdentifier(parent))
                }
            }
        }
    }

    private func scheduleFolderSettle(topFolder: String) {
        let delay = max(folderSettleDelay, 0.05) + 0.1
        lock.lock()
        settleTasks[topFolder]?.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.settleFolderAlbumsIfDue(topFolder: topFolder)
        }
        settleTasks[topFolder] = task
        lock.unlock()
    }

    private func metadata(for record: UploadFolderRecord) -> ImmichProviderMetadata {
        ImmichProviderItemBuilder.uploadFolderMetadata(
            relativePath: record.relativePath,
            creationDate: record.createdAt,
            modificationDate: record.lastActivity
        )
    }

    private func metadata(for record: UploadReceiptRecord) -> ImmichProviderMetadata {
        ImmichProviderItemBuilder.uploadReceiptMetadata(
            parentRawValue: record.parentRawValue,
            receiptId: record.receiptId,
            assetId: record.assetId,
            filename: record.filename,
            fileSize: record.fileSize,
            creationDate: record.createdAt,
            modificationDate: record.modificationDate
        )
    }

    private func topFolderName(forRelativePath relativePath: String) -> String {
        relativePath.split(separator: "/").first.map(String.init) ?? relativePath
    }

    private static func isSymbolicLinkOrAliasOnDisk(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isAliasFileKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return false }
        return values.isSymbolicLink == true || values.isAliasFile == true
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (attrs[.size] as? NSNumber)?.int64Value
    }

    private static func refusalError(_ message: String) -> NSError {
        NSError(
            domain: NSFileProviderErrorDomain,
            code: NSFileProviderError.cannotSynchronize.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func makePersistedStateLocked() -> PersistedState {
        PersistedState(
            revision: revision,
            folders: Array(folders.values),
            receipts: Array(receipts.values)
        )
    }

    private func loadState() {
        guard let stateFileURL,
              let data = try? Data(contentsOf: stateFileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let state = try? decoder.decode(PersistedState.self, from: data) else { return }
        lock.lock()
        revision = max(state.revision, 1)
        folders = Dictionary(uniqueKeysWithValues: state.folders.map { ($0.relativePath, $0) })
        receipts = Dictionary(uniqueKeysWithValues: state.receipts.map { ($0.identifier, $0) })
        lock.unlock()
    }

    private func saveState(_ state: PersistedState) {
        guard let stateFileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: stateFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(state)
            try data.write(to: stateFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFileURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = stateFileURL
            try? mutableURL.setResourceValues(values)
        } catch {
            Self.logger.debug("Upload-Status konnte nicht gespeichert werden: \(error.localizedDescription, privacy: .public)")
        }
    }
}
