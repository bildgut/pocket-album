import Foundation
import CoreGraphics
import Observation

/// Plattformneutrales Zustandsmodell für die interaktive Erstellung und Anpassung
/// von Bento-Collagen, Einzelbild-Statement-Designs und nahtlosen Carousels.
@Observable
@MainActor
final class BentoCollageViewModel {

    struct RemovedEntry: Equatable {
        let photo: BentoPhotoInput
        let index: Int
    }

    private(set) var photos: [BentoPhotoInput]
    let wasTruncated: Bool
    private(set) var imagesById: [String: CGImage] = [:]
    private(set) var removedHistory: [RemovedEntry] = []

    var config: BentoCollageConfig {
        didSet {
            if oldValue != config {
                scheduleOnDemandAnalysisIfNeeded()
                schedulePreviewRender()
            }
        }
    }

    private(set) var previewImage: CGImage?
    private(set) var lastLayout: BentoLayoutResult?
    var selectedSlotForSwap: Int?

    private(set) var isLoadingImages = false
    private(set) var isRendering = false
    private(set) var loadedCount = 0
    var errorMessage: String?

    /// Callback zur Rücksynchronisation geänderter Foto-IDs (z. B. mit `PhoneCollageAuswahl`).
    @ObservationIgnored var onPhotosChanged: (([String]) -> Void)?

    private let albumTitle: String?
    private let initialMetadata: BentoCollageMetadata
    private var lastAutoMetadata: BentoCollageMetadata
    let maxPreviewDimension: CGFloat
    let maxExportDimension: CGFloat
    private let imageFetcher: @Sendable (String) async -> CGImage?

    // Gecachte lokale Analyse-Ergebnisse
    @ObservationIgnored private var saliencyById: [String: CGPoint] = [:]
    @ObservationIgnored private var paletteById: [String: (colors: [BentoRGB], adaptive: BentoAdaptivePalette, adaptiveDark: BentoAdaptivePalette)] = [:]
    @ObservationIgnored private var foregroundMaskById: [String: CGImage] = [:]
    @ObservationIgnored private var foregroundMaskAttempted: Set<String> = []
    @ObservationIgnored private var mapSnapshotCache: (key: String, image: CGImage)?

    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var isRenderLoopRunning = false
    @ObservationIgnored private var needsAnotherRender = false
    @ObservationIgnored private var heroAnalysisTask: Task<Void, Never>?
    @ObservationIgnored private var mapTask: Task<Void, Never>?
    @ObservationIgnored private var hasStartedLoading = false

    init(
        photos: [BentoPhotoInput],
        albumTitle: String? = nil,
        initialStyle: BentoDesignStyle? = nil,
        initialTheme: BentoCollageTheme? = nil,
        initialAspect: BentoCollageAspect? = nil,
        initialFilmStock: AnalogFilmStock? = nil,
        maxPreviewDimension: CGFloat = 960,
        maxExportDimension: CGFloat = 2048,
        imageFetcher: @escaping @Sendable (String) async -> CGImage?
    ) {
        let clamped = Array(photos.prefix(BentoCollageLimits.maxPhotos))
        self.photos = clamped
        self.wasTruncated = photos.count > BentoCollageLimits.maxPhotos
        self.albumTitle = albumTitle
        let extracted = BentoMetadataExtractor.extract(from: clamped, albumTitle: albumTitle)
        self.initialMetadata = extracted
        self.lastAutoMetadata = extracted
        let resolvedStyle: BentoDesignStyle = if let initialStyle, initialStyle.isAvailable(for: clamped.count) {
            initialStyle
        } else {
            clamped.count == 1 ? .galleryFrame : .bento
        }
        self.config = BentoCollageConfig(
            style: resolvedStyle,
            theme: initialTheme ?? .editorial,
            aspect: initialAspect ?? .portrait4x5,
            filmStock: initialFilmStock ?? .portra400,
            metadata: extracted,
            layoutVariant: 0
        )
        self.maxPreviewDimension = maxPreviewDimension
        self.maxExportDimension = maxExportDimension
        self.imageFetcher = imageFetcher
        recomputeLayoutOnly()
    }

    // MARK: - Abgeleitete Eigenschaften

    var canRemovePhoto: Bool {
        photos.count > BentoCollageLimits.minPhotos
    }

    var canUndoRemoval: Bool {
        !removedHistory.isEmpty
    }

    var hasGPSCoordinates: Bool {
        photos.contains(where: \.hasCoordinate)
    }

    var availableStyles: [BentoDesignStyle] {
        BentoDesignStyle.allCases.filter { $0.isAvailable(for: photos.count) }
    }

    var variantCount: Int {
        effectiveStyleVariantCount
    }

    var variantNames: [String] {
        switch config.style {
        case .bento:
            return BentoLayoutEngine.variantNames(
                for: photos.count,
                canvasAspect: config.aspect.ratio,
                heroAspect: photos.first?.aspectRatio
            )
        case .galleryFrame:
            return ["Galerie", "Darkroom", "Ambient Blur"]
        case .editorialCover:
            return ["Classic Serif", "Swiss Modern", "Split Cover", "Poster"]
        case .colorSwatch:
            return ["Streifen", "Dots", "Farbkarte", "Seitenleiste"]
        case .analog35mm:
            return ["Leuchttisch", "Dark Scan", "Vollrahmen"]
        case .analog120:
            return ["6×7 Papier", "6×6 Quadrat", "Dark Scan"]
        case .halfFrame:
            return ["Half-Frame", "3er-Streifen", "Vertikal"]
        case .contactSheet:
            return ["Dunkel · Rot", "Dunkel · Gelb", "Leuchttisch", "Clean Proof"]
        case .cinemaStrip:
            return ["Cinemascope", "Storyboard", "2×2 Sequenz"]
        case .lookbook:
            return ["Editorial", "Galerie-Spalte", "Fokus + Rand"]
        case .overlayCard:
            return ["Ecke Rechts", "Ecke Links", "Doppel-Inset"]
        case .scrapbook:
            return ["Tisch", "Fächer", "Kaskade", "Pinboard"]
        case .carousel:
            return ["Over-the-Seam", "Ausstellung", "Panorama + Grid"]
        }
    }

    var effectiveStyleVariantCount: Int {
        max(1, variantNames.count)
    }

    func crop(for photoId: String) -> BentoSlotCrop {
        config.slotCrops[photoId] ?? .identity
    }

    // MARK: - Bildladen & Analyse

    func loadImagesIfNeeded() async {
        guard !hasStartedLoading else { return }
        hasStartedLoading = true
        await reloadImages()
    }

    func reloadImages() async {
        guard !photos.isEmpty else { return }
        isLoadingImages = true
        loadedCount = photos.filter { imagesById[$0.id] != nil }.count

        let pendingIds = photos.map(\.id).filter { imagesById[$0] == nil }
        let fetcher = imageFetcher

        await withTaskGroup(of: (String, CGImage?, CGPoint?).self) { group in
            let maxConcurrent = 4
            var nextIndex = 0

            while nextIndex < min(maxConcurrent, pendingIds.count) {
                let id = pendingIds[nextIndex]
                nextIndex += 1
                group.addTask {
                    let cg = await fetcher(id)
                    let saliency = cg.map { BentoVisualAnalyzer.computeSaliencyCenter(for: $0) }
                    return (id, cg, saliency)
                }
            }

            while let (id, image, saliency) = await group.next() {
                if let image {
                    imagesById[id] = image
                }
                if let saliency {
                    saliencyById[id] = saliency
                }
                loadedCount = photos.filter { imagesById[$0.id] != nil }.count
                if id == photos.first?.id {
                    scheduleHeroPaletteAndMaskIfNeeded()
                }
                schedulePreviewRender()

                if nextIndex < pendingIds.count {
                    let nextId = pendingIds[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let cg = await fetcher(nextId)
                        let sal = cg.map { BentoVisualAnalyzer.computeSaliencyCenter(for: $0) }
                        return (nextId, cg, sal)
                    }
                }
            }
        }

        isLoadingImages = false
        scheduleOnDemandAnalysisIfNeeded()
        schedulePreviewRender()
    }

    // MARK: - Foto-Bearbeitung (Tauschen, Hero, Entfernen, Undo, Verschieben, Crop)

    func handleSlotTap(index: Int) {
        guard photos.indices.contains(index) else { return }
        if let first = selectedSlotForSwap {
            if first == index {
                selectedSlotForSwap = nil
                return
            }
            photos.swapAt(first, index)
            selectedSlotForSwap = nil
            if first == 0 || index == 0 {
                scheduleHeroPaletteAndMaskIfNeeded()
            }
            onPhotosChanged?(photos.map(\.id))
            schedulePreviewRender()
        } else {
            selectedSlotForSwap = index
        }
    }

    /// Bewegt das gewählte Foto an Position 0 (Hero-Slot).
    func makeHero(index: Int) {
        guard photos.indices.contains(index), index != 0 else {
            selectedSlotForSwap = nil
            return
        }
        photos.swapAt(0, index)
        selectedSlotForSwap = nil
        scheduleHeroPaletteAndMaskIfNeeded()
        onPhotosChanged?(photos.map(\.id))
        schedulePreviewRender()
    }

    /// Entfernt ein Foto aus der aktuellen Zusammenstellung (mit Undo-Unterstützung).
    func removePhoto(at index: Int) {
        guard canRemovePhoto, photos.indices.contains(index) else { return }
        let removed = photos.remove(at: index)
        removedHistory.append(RemovedEntry(photo: removed, index: index))

        if let selected = selectedSlotForSwap {
            if selected == index {
                selectedSlotForSwap = nil
            } else if selected > index {
                selectedSlotForSwap = selected - 1
            }
        }

        if !config.style.isAvailable(for: photos.count) {
            config.style = config.style.singlePhotoFallback
        }

        let maxVariants = max(1, effectiveStyleVariantCount)
        if config.layoutVariant >= maxVariants {
            config.layoutVariant = config.layoutVariant % maxVariants
        }

        refreshAutoMetadataIfUnedited()
        if index == 0 {
            scheduleHeroPaletteAndMaskIfNeeded()
        }
        if config.metadata.showMapTile {
            scheduleMapSnapshotIfNeeded()
        }
        onPhotosChanged?(photos.map(\.id))
        schedulePreviewRender()
    }

    /// Stellt das zuletzt entfernte Foto an seiner ursprünglichen Position wieder her.
    func undoLastRemoval() {
        guard let entry = removedHistory.popLast() else { return }
        guard photos.count < BentoCollageLimits.maxPhotos else { return }
        let insertIndex = min(max(0, entry.index), photos.count)
        photos.insert(entry.photo, at: insertIndex)
        selectedSlotForSwap = nil

        refreshAutoMetadataIfUnedited()
        if insertIndex == 0 {
            scheduleHeroPaletteAndMaskIfNeeded()
        }
        if config.metadata.showMapTile {
            scheduleMapSnapshotIfNeeded()
        }
        onPhotosChanged?(photos.map(\.id))
        schedulePreviewRender()

        if imagesById[entry.photo.id] == nil {
            Task { await reloadImages() }
        }
    }

    func movePhoto(from source: Int, to destination: Int) {
        guard photos.indices.contains(source),
              destination >= 0, destination < photos.count,
              source != destination else { return }
        let item = photos.remove(at: source)
        photos.insert(item, at: destination)
        selectedSlotForSwap = nil
        if source == 0 || destination == 0 {
            scheduleHeroPaletteAndMaskIfNeeded()
        }
        onPhotosChanged?(photos.map(\.id))
        schedulePreviewRender()
    }

    func updateCrop(for photoId: String, offsetX: Double, offsetY: Double, zoom: Double) {
        let newCrop = BentoSlotCrop(offsetX: offsetX, offsetY: offsetY, zoom: zoom)
        if newCrop.isIdentity {
            config.slotCrops.removeValue(forKey: photoId)
        } else {
            config.slotCrops[photoId] = newCrop
        }
    }

    func updateCropZoom(for photoId: String, zoom: Double) {
        let current = crop(for: photoId)
        updateCrop(for: photoId, offsetX: current.offsetX, offsetY: current.offsetY, zoom: zoom)
    }

    func updateCropOffsetX(for photoId: String, offsetX: Double) {
        let current = crop(for: photoId)
        updateCrop(for: photoId, offsetX: offsetX, offsetY: current.offsetY, zoom: current.zoom)
    }

    func updateCropOffsetY(for photoId: String, offsetY: Double) {
        let current = crop(for: photoId)
        updateCrop(for: photoId, offsetX: current.offsetX, offsetY: offsetY, zoom: current.zoom)
    }

    func resetCrop(for photoId: String) {
        config.slotCrops.removeValue(forKey: photoId)
    }

    var isAnyTextVisible: Bool {
        config.metadata.showTitle || config.metadata.showLocation || config.metadata.showDate
    }

    func setAllTextVisible(_ visible: Bool) {
        config.metadata.showTitle = visible
        config.metadata.showLocation = visible
        config.metadata.showDate = visible
    }

    func cycleLayoutVariant() {
        let total = max(1, effectiveStyleVariantCount)
        config.layoutVariant = (config.layoutVariant + 1) % total
    }

    /// Würfelt Layout-Variante sowie Theme bzw. Filmstock für schnelle Variation durch.
    func shuffleLook() {
        let totalVariants = max(1, effectiveStyleVariantCount)
        if totalVariants > 1 {
            let nextVariant = (config.layoutVariant + 1) % totalVariants
            config.layoutVariant = nextVariant
        }
        if config.style.supportsThemeStrip {
            let themes = BentoCollageTheme.allCases
            if let idx = themes.firstIndex(of: config.theme), themes.count > 1 {
                let nextIdx = (idx + 3) % themes.count
                config.theme = themes[nextIdx]
            }
        } else if config.style.isAnalogStyle {
            let stocks = AnalogFilmStock.allCases
            if let idx = stocks.firstIndex(of: config.filmStock), stocks.count > 1 {
                config.filmStock = stocks[(idx + 1) % stocks.count]
            }
        }
    }

    func resetMetadata() {
        let fresh = BentoMetadataExtractor.extract(from: photos, albumTitle: albumTitle)
        lastAutoMetadata = fresh
        config.metadata = fresh
    }

    // MARK: - Vorschau-Rendering (Single-Flight-Coalescing)

    func schedulePreviewRender() {
        if isRenderLoopRunning {
            needsAnotherRender = true
            return
        }
        isRenderLoopRunning = true
        isRendering = true

        previewTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRenderLoopRunning = false
                self.isRendering = false
            }

            while true {
                self.needsAnotherRender = false
                let snapshotPhotos = self.photos
                let orderedImages: [CGImage?] = snapshotPhotos.map { self.imagesById[$0.id] }
                let currentConfig = self.config
                let maxDim = self.maxPreviewDimension
                let renderContext = self.buildRenderContext(photos: snapshotPhotos, isPreview: true)

                let rendered = await Task.detached(priority: .userInitiated) { () -> (CGImage, BentoLayoutResult)? in
                    BentoCollageRenderer.renderWithLayout(
                        images: orderedImages,
                        config: currentConfig,
                        maxDimension: maxDim,
                        renderContext: renderContext
                    )
                }.value

                guard !Task.isCancelled else { return }
                self.previewImage = rendered?.0
                self.lastLayout = rendered?.1

                if !self.needsAnotherRender {
                    break
                }
            }
        }
    }

    // MARK: - Export (Einzelbild & Carousel-Serie)

    func exportJPEGData(quality: CGFloat = 0.92) async throws -> Data {
        let snapshotPhotos = photos
        let orderedImages: [CGImage?] = snapshotPhotos.map { imagesById[$0.id] }
        let currentConfig = config
        let maxDim = maxExportDimension
        let renderContext = buildRenderContext(photos: snapshotPhotos, isPreview: false)
        return try await Task.detached(priority: .userInitiated) {
            try BentoCollageRenderer.renderJPEGData(
                images: orderedImages,
                config: currentConfig,
                maxDimension: maxDim,
                quality: quality,
                renderContext: renderContext
            )
        }.value
    }

    func exportPNGData() async throws -> Data {
        let snapshotPhotos = photos
        let orderedImages: [CGImage?] = snapshotPhotos.map { imagesById[$0.id] }
        let currentConfig = config
        let maxDim = maxExportDimension
        let renderContext = buildRenderContext(photos: snapshotPhotos, isPreview: false)
        return try await Task.detached(priority: .userInitiated) {
            try BentoCollageRenderer.renderPNGData(
                images: orderedImages,
                config: currentConfig,
                maxDimension: maxDim,
                renderContext: renderContext
            )
        }.value
    }

    func writeTempJPEG(quality: CGFloat = 0.92) async throws -> (fileURL: URL, tempDir: URL, filename: String) {
        let data = try await exportJPEGData(quality: quality)
        let filename = BentoCollageRenderer.suggestedFilename(metadata: config.metadata, fileExtension: "jpg")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bento-collage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent(filename, isDirectory: false)
        try data.write(to: fileURL, options: .atomic)
        return (fileURL, tempDir, filename)
    }

    func exportCarouselJPEGDatas(quality: CGFloat = 0.92) async throws -> [Data] {
        let snapshotPhotos = photos
        let orderedImages: [CGImage?] = snapshotPhotos.map { imagesById[$0.id] }
        let currentConfig = config
        let renderContext = buildRenderContext(photos: snapshotPhotos, isPreview: false)
        return try await Task.detached(priority: .userInitiated) {
            try BentoCarouselRenderer.renderSlideJPEGDatas(
                images: orderedImages,
                photos: snapshotPhotos,
                config: currentConfig,
                slideMaxHeight: 1350,
                quality: quality,
                saliencyById: renderContext.saliencyById,
                adaptivePalette: renderContext.adaptivePalette,
                mapSnapshot: renderContext.mapSnapshot,
                cropRectProvider: { src, dst, focus, crop in
                    BentoCollageRenderer.aspectFillCropRect(imageSize: src, targetSize: dst, focusPoint: focus, crop: crop)
                }
            )
        }.value
    }

    func writeTempCarouselJPEGs(quality: CGFloat = 0.92) async throws -> (fileURLs: [URL], tempDir: URL) {
        let slideDatas = try await exportCarouselJPEGDatas(quality: quality)
        let baseName = BentoCollageRenderer.suggestedFilename(metadata: config.metadata, fileExtension: "jpg")
            .replacingOccurrences(of: ".jpg", with: "")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bento-carousel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var urls: [URL] = []
        for (idx, data) in slideDatas.enumerated() {
            let name = String(format: "%02d-%@.jpg", idx + 1, baseName)
            let url = tempDir.appendingPathComponent(name, isDirectory: false)
            try data.write(to: url, options: .atomic)
            urls.append(url)
        }
        return (urls, tempDir)
    }

    // MARK: - Private Helfer

    private func buildRenderContext(photos: [BentoPhotoInput], isPreview: Bool) -> BentoRenderContext {
        let heroId = photos.first?.id
        let heroPalette = heroId.flatMap { paletteById[$0] }
        let heroMask = heroId.flatMap { foregroundMaskById[$0] }
        let mapKey = mapCacheKey(for: photos)
        let mapImage = (mapSnapshotCache?.key == mapKey) ? mapSnapshotCache?.image : nil

        return BentoRenderContext(
            photos: photos,
            saliencyById: saliencyById,
            adaptivePalette: heroPalette?.adaptive,
            adaptiveDarkPalette: heroPalette?.adaptiveDark,
            dominantColors: heroPalette?.colors ?? [],
            heroForegroundMask: heroMask,
            mapSnapshot: mapImage,
            isPreview: isPreview
        )
    }

    private func scheduleOnDemandAnalysisIfNeeded() {
        scheduleHeroPaletteAndMaskIfNeeded()
        if config.metadata.showMapTile && hasGPSCoordinates {
            scheduleMapSnapshotIfNeeded()
        }
    }

    private func scheduleHeroPaletteAndMaskIfNeeded() {
        guard let heroId = photos.first?.id, let heroImage = imagesById[heroId] else { return }
        let needsPalette = paletteById[heroId] == nil
        let needsMask = config.style == .editorialCover
            && config.metadata.showDepthTitle
            && !foregroundMaskAttempted.contains(heroId)

        guard needsPalette || needsMask else { return }

        heroAnalysisTask?.cancel()
        heroAnalysisTask = Task { [weak self] in
            let computed = await Task.detached(priority: .utility) { () -> (colors: [BentoRGB], adaptive: BentoAdaptivePalette, adaptiveDark: BentoAdaptivePalette, mask: CGImage?, attemptedMask: Bool) in
                let colors: [BentoRGB]
                let adaptive: BentoAdaptivePalette
                let adaptiveDark: BentoAdaptivePalette
                if needsPalette {
                    colors = BentoVisualAnalyzer.extractPalette(from: heroImage, count: 5)
                    adaptive = BentoVisualAnalyzer.adaptiveThemePalette(from: heroImage, forceDark: false)
                    adaptiveDark = BentoVisualAnalyzer.adaptiveThemePalette(from: heroImage, forceDark: true)
                } else {
                    colors = []
                    adaptive = BentoAdaptivePalette(
                        background: BentoCollageTheme.editorial.backgroundRGB,
                        title: BentoCollageTheme.editorial.titleRGB,
                        meta: BentoCollageTheme.editorial.metaRGB,
                        accent: BentoCollageTheme.editorial.accentRGB
                    )
                    adaptiveDark = BentoAdaptivePalette(
                        background: BentoCollageTheme.cinema.backgroundRGB,
                        title: BentoCollageTheme.cinema.titleRGB,
                        meta: BentoCollageTheme.cinema.metaRGB,
                        accent: BentoCollageTheme.cinema.accentRGB
                    )
                }
                let mask = needsMask ? BentoVisualAnalyzer.generateForegroundMask(for: heroImage) : nil
                return (colors, adaptive, adaptiveDark, mask, needsMask)
            }.value

            guard !Task.isCancelled, let self else { return }
            if needsPalette {
                self.paletteById[heroId] = (computed.colors, computed.adaptive, computed.adaptiveDark)
            }
            if computed.attemptedMask {
                self.foregroundMaskAttempted.insert(heroId)
                if let mask = computed.mask {
                    self.foregroundMaskById[heroId] = mask
                }
            }
            self.schedulePreviewRender()
        }
    }

    private func scheduleMapSnapshotIfNeeded() {
        let coords = BentoMapSnapshotRenderer.coordinates(from: photos)
        guard !coords.isEmpty else { return }
        let key = mapCacheKey(for: photos)
        guard mapSnapshotCache?.key != key else { return }

        let palette = config.theme.resolvedPalette(adaptive: photos.first.flatMap { paletteById[$0.id]?.adaptive })
        let isDark = config.theme.isDark
        let accent = palette.accent

        mapTask?.cancel()
        mapTask = Task { [weak self] in
            let snap = await BentoMapSnapshotRenderer.renderMapSnapshot(
                coordinates: coords,
                size: CGSize(width: 640, height: 640),
                isDark: isDark,
                accent: accent
            )
            guard !Task.isCancelled, let self, let snap else { return }
            self.mapSnapshotCache = (key: key, image: snap)
            self.schedulePreviewRender()
        }
    }

    private func mapCacheKey(for photos: [BentoPhotoInput]) -> String {
        let coords = BentoMapSnapshotRenderer.coordinates(from: photos)
        let coordKey = coords.map { String(format: "%.3f,%.3f", $0.latitude, $0.longitude) }.joined(separator: ";")
        return "\(coordKey)|\(config.theme.rawValue)"
    }

    private func refreshAutoMetadataIfUnedited() {
        let fresh = BentoMetadataExtractor.extract(from: photos, albumTitle: albumTitle)
        var current = config.metadata
        if current.location == lastAutoMetadata.location {
            current.location = fresh.location
        }
        if current.dateText == lastAutoMetadata.dateText {
            current.dateText = fresh.dateText
        }
        lastAutoMetadata = fresh
        if current != config.metadata {
            config.metadata = current
        }
    }

    private func recomputeLayoutOnly() {
        let aspectRatios = photos.map(\.aspectRatio)
        lastLayout = BentoLayoutEngine.calculateLayout(
            photoCount: photos.count,
            config: config,
            maxDimension: maxPreviewDimension,
            photoAspectRatios: aspectRatios
        )
    }
}
