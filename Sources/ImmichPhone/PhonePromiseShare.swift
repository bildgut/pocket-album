import LinkPresentation
import Nuke
import os
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Ein Element für das sofortige iOS-Teilenblatt mit Promise-Nachladen.
struct PhonePromiseShareItem: Sendable, Hashable {
    let id: String
    let isVideo: Bool
    let originalFileName: String?
    let type: UTType?
    let localFilePath: String?
    let monthKey: String?

    init(
        id: String,
        isVideo: Bool = false,
        originalFileName: String? = nil,
        type: UTType? = nil,
        localFilePath: String? = nil,
        monthKey: String? = nil
    ) {
        self.id = id
        self.isVideo = isVideo
        self.originalFileName = originalFileName
        self.type = type
        self.localFilePath = localFilePath
        self.monthKey = monthKey
    }

    init(asset: Asset, localFilePath: String? = nil) {
        self.id = asset.id
        self.isVideo = asset.type == .video
        self.originalFileName = asset.originalFileName.isEmpty ? nil : asset.originalFileName
        self.type = Self.resolvedType(fileName: self.originalFileName, isVideo: self.isVideo)
        self.localFilePath = localFilePath
        self.monthKey = asset.monthKey
    }

    static func resolvedType(fileName: String?, isVideo: Bool) -> UTType? {
        guard let fileName else { return nil }
        let ext = (fileName as NSString).pathExtension
        guard !ext.isEmpty,
              let resolved = UTType(filenameExtension: ext),
              !resolved.isDynamic,
              resolved.conforms(to: .image) || resolved.conforms(to: .movie) || resolved.conforms(to: .audio) else {
            return nil
        }
        return resolved
    }
}

/// Inhalt eines sofortigen iOS-Teilenblatts.
struct PhonePromiseShareContent {
    let items: [PhonePromiseShareItem]
    let apiClient: ImmichAPIClient?
    let pipeline: ImagePipeline?
    let modelContainer: ModelContainer?
    let onCreateLink: (@MainActor ([String]) -> Void)?
    let onAddToLink: (@MainActor ([String]) -> Void)?
    let onError: (@MainActor @Sendable (any Error) -> Void)?

    init(
        items: [PhonePromiseShareItem],
        apiClient: ImmichAPIClient?,
        pipeline: ImagePipeline? = nil,
        modelContainer: ModelContainer? = nil,
        onCreateLink: (@MainActor ([String]) -> Void)? = nil,
        onAddToLink: (@MainActor ([String]) -> Void)? = nil,
        onError: (@MainActor @Sendable (any Error) -> Void)? = nil
    ) {
        self.items = items
        self.apiClient = apiClient
        self.pipeline = pipeline
        self.modelContainer = modelContainer
        self.onCreateLink = onCreateLink
        self.onAddToLink = onAddToLink
        self.onError = onError
    }

    var offersLinks: Bool {
        !items.isEmpty && (onCreateLink != nil || onAddToLink != nil)
    }
}

/// Identifizierbare Anfrage für `.promiseShareSheet(item:)`.
struct PhonePromiseShareRequest: Identifiable {
    let id = UUID()
    let content: PhonePromiseShareContent

    init(content: PhonePromiseShareContent) {
        self.content = content
    }
}

extension View {
    /// Öffnet das sofortige `UIActivityViewController`-Teilenblatt über UIKit, sobald `request`
    /// gesetzt ist, und leert die Bindung nach dem endgültigen Schließen.
    func promiseShareSheet(
        item request: Binding<PhonePromiseShareRequest?>,
        fromTop: Bool = false,
        onClose: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        background(
            PhonePromiseSharePresenter(
                request: request,
                fromTop: fromTop,
                onClose: onClose
            )
        )
    }
}

/// UIKit-Präsentator für das sofortige Teilenblatt ohne doppelten Sheet-Rahmen.
private struct PhonePromiseSharePresenter: UIViewControllerRepresentable {
    @Binding var request: PhonePromiseShareRequest?
    var fromTop = false
    let onClose: (Bool) -> Void

    final class Coordinator {
        var shownID: UUID?
        var sheet: PhonePromiseShareController?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        let coordinator = context.coordinator
        guard let request else {
            coordinator.shownID = nil
            return
        }
        guard coordinator.shownID != request.id else { return }
        coordinator.shownID = request.id

        let binding = $request
        let requestID = request.id
        let sheet = PhonePromiseShareController.make(request.content)
        let onClose = onClose
        sheet.onClose = { [weak coordinator] completed in
            if coordinator?.sheet === sheet { coordinator?.sheet = nil }
            if binding.wrappedValue?.id == requestID { binding.wrappedValue = nil }
            onClose(completed)
        }
        coordinator.sheet = sheet

        Task { @MainActor in
            var presenter = controller
            while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
                presenter = presented
            }
            if let popover = sheet.popoverPresentationController {
                let view = controller.view!
                popover.sourceView = view
                popover.sourceRect = fromTop
                    ? CGRect(x: view.bounds.minX + 98, y: view.safeAreaInsets.top + 22, width: 1, height: 1)
                    : CGRect(x: view.bounds.minX + 40, y: view.bounds.maxY - 40, width: 1, height: 1)
            }
            presenter.present(sheet, animated: true)
        }
    }
}

/// Direkter `UIViewControllerRepresentable`-Wrapper für Aufrufer mit eigener `.sheet`-Präsentation.
struct PhonePromiseShareSheet: UIViewControllerRepresentable {
    let content: PhonePromiseShareContent
    var onClose: ((Bool) -> Void)? = nil

    func makeUIViewController(context: Context) -> PhonePromiseShareController {
        let controller = PhonePromiseShareController.make(content)
        controller.onClose = onClose
        return controller
    }

    func updateUIViewController(_ controller: PhonePromiseShareController, context: Context) {}
}

/// `UIActivityViewController` mit Promise-Items, `LPLinkMetadata`-Vorschau und eigenen
/// Link-Aktionen (`Immich-Link erstellen…`, `Zu Link hinzufügen…`), die ohne Download laufen.
final class PhonePromiseShareController: UIActivityViewController {
    var onClose: ((Bool) -> Void)?
    private var downloads: PhonePromiseDownloads?
    private var pendingLinkAction: (@MainActor () -> Void)?
    private var activityCancelled = false
    private var closed = false

    static func make(_ content: PhonePromiseShareContent) -> PhonePromiseShareController {
        PhonePromiseDownloads.sweepOldFolders()
        _ = PhoneTeilenAblage.raeumeAuf()

        let downloads = PhonePromiseDownloads(
            apiClient: content.apiClient,
            modelContainer: content.modelContainer,
            report: content.onError ?? { error in
                AppLogger.library.error("PhonePromiseShare Fehler: \(error.localizedDescription, privacy: .public)")
            }
        )

        let providers = content.items.map(downloads.provider)
        let metadata = headerMetadata(content)
        let sources = providers.enumerated().map { index, provider in
            PhonePromiseItemSource(provider: provider, metadata: index == 0 ? metadata : nil)
        }

        final class ControllerRef {
            weak var controller: PhonePromiseShareController?
        }

        let assetIDs = content.items.map(\.id)
        var activities: [UIActivity] = []
        let ref = ControllerRef()

        if let onCreateLink = content.onCreateLink, !assetIDs.isEmpty {
            activities.append(
                PhonePromiseLinkActivity(kind: .create) {
                    if let controller = ref.controller {
                        controller.pendingLinkAction = { onCreateLink(assetIDs) }
                    } else {
                        onCreateLink(assetIDs)
                    }
                }
            )
        }

        if let onAddToLink = content.onAddToLink, !assetIDs.isEmpty {
            activities.append(
                PhonePromiseLinkActivity(kind: .add) {
                    if let controller = ref.controller {
                        controller.pendingLinkAction = { onAddToLink(assetIDs) }
                    } else {
                        onAddToLink(assetIDs)
                    }
                }
            )
        }

        let controller = PhonePromiseShareController(
            activityItems: sources,
            applicationActivities: activities.isEmpty ? nil : activities
        )
        ref.controller = controller
        controller.downloads = downloads
        controller.watchCompletion()
        return controller
    }

    static func address(_ url: URL) -> PhonePromiseShareController {
        let controller = PhonePromiseShareController(activityItems: [url], applicationActivities: nil)
        controller.watchCompletion()
        return controller
    }

    static func addresses(_ urls: [URL]) -> PhonePromiseShareController {
        let controller = PhonePromiseShareController(activityItems: urls, applicationActivities: nil)
        controller.watchCompletion()
        return controller
    }

    private static func headerMetadata(_ content: PhonePromiseShareContent) -> LPLinkMetadata {
        let metadata = LPLinkMetadata()
        let videos = content.items.filter(\.isVideo).count
        let count = content.items.count
        if videos == 0 {
            metadata.title = String(localized: "\(count) photos")
        } else if videos == count {
            metadata.title = String(localized: "\(count) videos")
        } else {
            metadata.title = String(localized: "\(count) items")
        }

        if let first = content.items.first,
           let apiClient = content.apiClient,
           let pipeline = content.pipeline {
            let thumbURL = apiClient.thumbnailURL(assetId: first.id, size: .thumbnail)
            let request = ImageRequest(url: thumbURL)
            if let cached = pipeline.cache[request] {
                metadata.iconProvider = NSItemProvider(object: cached.image)
            } else {
                let provider = NSItemProvider()
                provider.registerObject(ofClass: UIImage.self, visibility: .all) { completion in
                    Task {
                        let image = try? await pipeline.image(for: request)
                        completion(image, nil)
                    }
                    return nil
                }
                metadata.iconProvider = provider
            }
        }
        return metadata
    }

    private func watchCompletion() {
        completionWithItemsHandler = { [weak self] activityType, completed, _, _ in
            let chosen = activityType?.rawValue ?? "keine Auswahl"
            PhonePromiseDownloads.log.info("PhonePromiseShare: \(chosen, privacy: .public) beendet (done=\(completed))")
            guard let self else { return }
            if activityType == nil || completed || self.isGone {
                self.close(completed)
            } else {
                self.activityCancelled = true
                self.downloads?.removeFiles()
            }
        }
    }

    private var isGone: Bool {
        presentingViewController == nil || isBeingDismissed
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed, activityCancelled {
            close(false)
        }
    }

    private func close(_ completed: Bool) {
        guard !closed else { return }
        closed = true
        downloads?.close()
        let callback = pendingLinkAction
        pendingLinkAction = nil
        onClose?(completed)
        onClose = nil
        if let callback {
            Task { @MainActor in
                callback()
            }
        }
    }
}

// MARK: - Eigene Link-Aktionen (0 Bytes Download)

final class PhonePromiseLinkActivity: UIActivity, @unchecked Sendable {
    enum Kind {
        case create
        case add
    }

    private static let typePrefix = "com.ralksta.pocketalbum.share."

    private let kind: Kind
    private let customTitle: String?
    private let onPerform: @MainActor () -> Void

    init(
        kind: Kind,
        title: String? = nil,
        onPerform: @escaping @MainActor () -> Void
    ) {
        self.kind = kind
        self.customTitle = title
        self.onPerform = onPerform
        super.init()
    }

    static func isOwn(_ type: UIActivity.ActivityType?) -> Bool {
        type?.rawValue.hasPrefix(typePrefix) == true
    }

    override class var activityCategory: UIActivity.Category { .action }

    override var activityType: UIActivity.ActivityType? {
        UIActivity.ActivityType(Self.typePrefix + (kind == .create ? "createLink" : "addToLink"))
    }

    override var activityTitle: String? {
        if let customTitle { return customTitle }
        return kind == .create
            ? String(localized: "Immich-Link erstellen…")
            : String(localized: "Zu Link hinzufügen…")
    }

    override var activityImage: UIImage? {
        UIImage(systemName: kind == .create ? "link.badge.plus" : "link")
    }

    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }

    override func perform() {
        MainActor.assumeIsolated {
            onPerform()
            activityDidFinish(true)
        }
    }
}

// MARK: - Promise Downloads & Lokaler Fast-Path

private final class PhonePromiseDownloads: @unchecked Sendable {
    static let log = Logger(subsystem: "com.ralksta.pocketalbum", category: "share")
    private static let folderPrefix = "ImmichShare-"
    private static let maxAge: TimeInterval = 3600

    private struct State {
        var folder: URL?
        var closed = false
        var tasks: [UUID: Task<Void, Never>] = [:]
    }

    private let lock = NSLock()
    private var state = State()
    private let apiClient: ImmichAPIClient?
    private let modelContainer: ModelContainer?
    private let base: URL
    private let report: @MainActor @Sendable (any Error) -> Void

    init(
        apiClient: ImmichAPIClient?,
        modelContainer: ModelContainer?,
        base: URL = FileManager.default.temporaryDirectory,
        report: @escaping @MainActor @Sendable (any Error) -> Void
    ) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
        self.base = base
        self.report = report
    }

    deinit {
        let folder = withState { current -> URL? in
            let existing = current.folder
            current.folder = nil
            return existing
        }
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Immer `registerItem(forTypeIdentifier:)` verwenden, damit iOS die Datei nicht vorzeitig löscht
    /// (etwa bevor „In Dateien sichern“ sie liest).
    func provider(_ item: PhonePromiseShareItem) -> NSItemProvider {
        let type = item.type ?? (item.isVideo ? .movie : .image)
        let provider = NSItemProvider()
        if let name = item.originalFileName, !name.isEmpty {
            let stem = (name as NSString).deletingPathExtension
            if !stem.isEmpty {
                provider.suggestedName = stem
            }
        }
        provider.registerItem(forTypeIdentifier: type.identifier) { [self] completion, _, _ in
            guard let completion else { return }
            load({ file, error in completion(file as NSURL?, error) }) {
                try await self.resolve(item)
            }
        }
        return provider
    }

    /// Platzhalter beim Aufbau der Share-Sheet-Oberfläche, damit vor der Zielwahl kein Byte geladen wird.
    static func placeholder(for provider: NSItemProvider) -> NSItemProvider {
        let placeholder = NSItemProvider()
        placeholder.suggestedName = provider.suggestedName
        for type in provider.registeredTypeIdentifiers {
            placeholder.registerItem(forTypeIdentifier: type) { completion, _, _ in
                completion?(nil, CocoaError(.featureUnsupported))
            }
        }
        return placeholder
    }

    private func load(
        _ completion: @escaping @Sendable (URL?, (any Error)?) -> Void,
        _ work: @escaping @Sendable () async throws -> URL
    ) {
        let key = UUID()
        Self.log.info("PhonePromiseShare: Original angefordert")
        let alreadyClosed = withState { current -> Bool in
            guard !current.closed else { return true }
            current.tasks[key] = Task { [self] in
                do {
                    let file = try await work()
                    completion(file, nil)
                } catch {
                    completion(nil, error)
                    if !Self.isCancellation(error) {
                        await report(error)
                    }
                }
                _ = withState { $0.tasks.removeValue(forKey: key) }
            }
            return false
        }
        if alreadyClosed {
            completion(nil, CancellationError())
        }
    }

    private func resolve(_ item: PhonePromiseShareItem) async throws -> URL {
        try Task.checkCancellation()
        let lookup = lookupLocalAsset(for: item)
        let weg = PhoneTeilenWeg.bestimme(
            lokal: lookup.localURL,
            hatServer: apiClient != nil,
            originalName: { _ in lookup.originalName }
        )

        switch weg {
        case .lokal(let url):
            return try stageLocalURL(url, fallbackName: lookup.originalName ?? item.id, assetId: item.id)

        case .server(let ersatz):
            guard let apiClient else {
                if let ersatz {
                    return try stageLocalURL(ersatz, fallbackName: lookup.originalName ?? item.id, assetId: item.id)
                }
                throw APIError.operationFailed("Keine Serververbindung und keine lokale Datei vorhanden.")
            }
            do {
                let downloaded = try await downloadOriginal(item: item, apiClient: apiClient)
                if let ersatz {
                    Self.cleanupTeilenStageIfNeeded(ersatz)
                }
                return downloaded
            } catch {
                if !Self.isCancellation(error), let ersatz {
                    Self.log.info("PhonePromiseShare \(item.id, privacy: .public): lokaler Ersatz nach Ladefehler")
                    return try stageLocalURL(ersatz, fallbackName: lookup.originalName ?? item.id, assetId: item.id)
                }
                if let ersatz {
                    Self.cleanupTeilenStageIfNeeded(ersatz)
                }
                throw error
            }

        case .nichts:
            throw APIError.operationFailed("Für dieses Objekt ist weder eine lokale Datei noch eine Serververbindung verfügbar.")
        }
    }

    private func lookupLocalAsset(for item: PhonePromiseShareItem) -> (localURL: URL?, originalName: String?) {
        var resolvedURL = item.localFilePath.flatMap { LocalFileCacheManager.localFileURL(forPath: $0) }
        var originalName = item.originalFileName
        var monthKey = item.monthKey

        let container = modelContainer ?? PhoneModelContainer.shared
        let context = ModelContext(container)
        let assetId = item.id
        var descriptor = FetchDescriptor<CachedAsset>(
            predicate: #Predicate<CachedAsset> { $0.assetId == assetId }
        )
        descriptor.fetchLimit = 1
        if let cached = try? context.fetch(descriptor).first {
            if originalName?.isEmpty ?? true, !cached.originalFileName.isEmpty {
                originalName = cached.originalFileName
            }
            if monthKey?.isEmpty ?? true, !cached.monthKey.isEmpty {
                monthKey = cached.monthKey
            }
            if resolvedURL == nil {
                resolvedURL = LocalFileCacheManager.localFileURL(forPath: cached.localFilePath)
            }
        }

        // Falls `OfflinePin` eine Cache-Datei erzeugt hat, deren Relativpfad noch nicht
        // im Store steht, direkt im OriginalCache nach der besten Fassung schauen.
        if resolvedURL == nil, let monthKey, !monthKey.isEmpty {
            let pinnedIDs = OfflinePinStore.allPinnedAssetIds(in: context)
            if pinnedIDs.contains(item.id) || item.localFilePath == nil {
                for fassung in [OfflineFassung.original, .vorschau, .klein] {
                    if let path = LocalFileCacheManager.existingCachedPath(
                        assetId: item.id,
                        monthKey: monthKey,
                        fassung: fassung
                    ), let url = LocalFileCacheManager.localFileURL(forPath: path) {
                        resolvedURL = url
                        break
                    }
                }
            }
        }

        return (resolvedURL, originalName)
    }

    private func downloadOriginal(item: PhonePromiseShareItem, apiClient: ImmichAPIClient) async throws -> URL {
        let folder = try makeItemFolder()
        let placeholder = folder.appendingPathComponent(".download-\(UUID().uuidString)")
        let serverFilename: String
        do {
            serverFilename = try await apiClient.downloadOriginalToFile(
                assetId: item.id,
                destinationURL: placeholder
            )
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }

        try Task.checkCancellation()
        let preferred = serverFilename.isEmpty ? (item.originalFileName ?? item.id) : serverFilename
        let safeName = PhoneTeilenAblage.sichererName(preferred, assetId: item.id)
        let finalURL = folder.appendingPathComponent(safeName)

        do {
            try withState { current in
                guard !current.closed else { throw CancellationError() }
                if placeholder.path != finalURL.path {
                    try? FileManager.default.removeItem(at: finalURL)
                    try FileManager.default.moveItem(at: placeholder, to: finalURL)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return finalURL
    }

    private func stageLocalURL(_ sourceURL: URL, fallbackName: String, assetId: String) throws -> URL {
        let folder = try makeItemFolder()
        let name = PhoneTeilenAblage.sichererName(
            sourceURL.lastPathComponent.isEmpty ? fallbackName : sourceURL.lastPathComponent,
            assetId: assetId
        )
        let destination = folder.appendingPathComponent(name)
        let manager = FileManager.default
        let parent = sourceURL.deletingLastPathComponent()

        if parent.lastPathComponent.hasPrefix(PhoneTeilenAblage.praefix) {
            try? manager.removeItem(at: destination)
            try manager.moveItem(at: sourceURL, to: destination)
            try? manager.removeItem(at: parent)
        } else {
            do {
                try manager.linkItem(at: sourceURL, to: destination)
            } catch {
                try manager.copyItem(at: sourceURL, to: destination)
            }
        }
        return destination
    }

    private static func cleanupTeilenStageIfNeeded(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent.hasPrefix(PhoneTeilenAblage.praefix) {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    private func makeItemFolder() throws -> URL {
        try withState { current in
            guard !current.closed else { throw CancellationError() }
            let root = current.folder ?? base.appendingPathComponent(
                "\(Self.folderPrefix)\(UUID().uuidString)",
                isDirectory: true
            )
            current.folder = root
            let itemFolder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: itemFolder, withIntermediateDirectories: true)
            return itemFolder
        }
    }

    func removeFiles() {
        let folder = withState { current -> URL? in
            let existing = current.folder
            current.folder = nil
            return existing
        }
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func close() {
        let (tasks, folder): ([Task<Void, Never>], URL?) = withState { current in
            current.closed = true
            let active = Array(current.tasks.values)
            current.tasks.removeAll()
            let existing = current.folder
            current.folder = nil
            return (active, existing)
        }
        for task in tasks {
            task.cancel()
        }
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func sweepOldFolders(
        in directory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .isDirectoryKey]
        let entries = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let cutoff = now.addingTimeInterval(-maxAge)
        for entry in entries where entry.lastPathComponent.hasPrefix(folderPrefix) {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true,
                  let timestamp = values.contentModificationDate ?? values.creationDate,
                  timestamp < cutoff else { continue }
            try? manager.removeItem(at: entry)
        }
    }

    private func withState<T>(_ body: (inout State) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return true }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError { return true }
        return false
    }
}

// MARK: - UIActivityItemSource

private final class PhonePromiseItemSource: NSObject, UIActivityItemSource {
    let provider: NSItemProvider
    let metadata: LPLinkMetadata?

    init(provider: NSItemProvider, metadata: LPLinkMetadata?) {
        self.provider = provider
        self.metadata = metadata
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        PhonePromiseDownloads.placeholder(for: provider)
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        PhonePromiseLinkActivity.isOwn(activityType) ? "" : provider
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        metadata
    }
}
