import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhoneCollageAnfrage: Identifiable {
    let id = UUID()
    let photos: [BentoPhotoInput]
    let albumTitle: String?
}

private struct PhoneCollageTeilenItem: Identifiable {
    let id = UUID()
    let urls: [URL]
    let tempDir: URL
}

private struct BentoCollageJPEGDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.jpeg] }
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// iOS- & iPadOS-Vollbild-Studio für Bento-Collagen, Einzelbild-Designs und Carousels.
///
/// Fixierte Live-Bühne, Top-Bar-Export, kompaktes 5-Tab-Daumen-Dock (`Stil | Look | Format | Text | Fotos`),
/// Ausschnitt-Modus mit direktem 1-Finger-Pan + 2-Finger-Pinch sowie automatischem 2-Spalten-Layout auf iPad & Querformat.
struct PhoneBentoCollageSheet: View {
    private enum DockTab: String, CaseIterable, Identifiable {
        case style = "Stil"
        case look = "Look"
        case format = "Format"
        case text = "Text"
        case photos = "Fotos"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .style: return "square.grid.2x2"
            case .look: return "paintpalette"
            case .format: return "aspectratio"
            case .text: return "textformat"
            case .photos: return "photo.stack"
            }
        }
    }

    private enum TextFocus: Hashable {
        case title
        case subtitle
        case location
        case date
    }

    let apiClient: ImmichAPIClient
    let onDone: () -> Void
    let onPhotosChanged: (([String]) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("bentoStudio.lastStyle", store: AppEnvironment.defaults) private var lastStyleRaw = BentoDesignStyle.bento.rawValue
    @AppStorage("bentoStudio.lastTheme", store: AppEnvironment.defaults) private var lastThemeRaw = BentoCollageTheme.editorial.rawValue
    @AppStorage("bentoStudio.lastAspect", store: AppEnvironment.defaults) private var lastAspectRaw = BentoCollageAspect.portrait4x5.rawValue
    @AppStorage("bentoStudio.lastFilmStock", store: AppEnvironment.defaults) private var lastFilmStockRaw = AnalogFilmStock.portra400.rawValue

    @State private var viewModel: BentoCollageViewModel
    @State private var activeTab: DockTab = .style
    @State private var cropEditingSlotIndex: Int?
    @State private var panStartCrop: BentoSlotCrop?
    @State private var pinchBaseZoom: Double?
    @State private var showUndoToast = false
    @State private var undoToastTask: Task<Void, Never>?
    @State private var draggingPhotoId: String?
    @State private var dropTargetPhotoId: String?

    @FocusState private var textFocus: TextFocus?

    @State private var teilenItem: PhoneCollageTeilenItem?
    @State private var pendingCleanupTempDir: URL?
    @State private var exportDocument: BentoCollageJPEGDocument?
    @State private var zeigtDateiExport = false
    @State private var isExporting = false
    @State private var copiedFeedback = false
    @State private var errorMessage: String?

    /// Kontrastreicher Primär-CTA-Ton für weiße Schrift (≥ 4,5:1).
    private static let primaryCTA = Color(red: 0.78, green: 0.14, blue: 0.34)

    init(
        photos: [BentoPhotoInput],
        albumTitle: String?,
        apiClient: ImmichAPIClient,
        onDone: @escaping () -> Void = {},
        onPhotosChanged: (([String]) -> Void)? = nil
    ) {
        self.apiClient = apiClient
        self.onDone = onDone
        self.onPhotosChanged = onPhotosChanged
        let byId = Dictionary(photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let defaults = AppEnvironment.defaults
        let savedStyle = defaults.string(forKey: "bentoStudio.lastStyle").flatMap(BentoDesignStyle.init(rawValue:))
        let savedTheme = defaults.string(forKey: "bentoStudio.lastTheme").flatMap(BentoCollageTheme.init(rawValue:))
        let savedAspect = defaults.string(forKey: "bentoStudio.lastAspect").flatMap(BentoCollageAspect.init(rawValue:))
        let savedStock = defaults.string(forKey: "bentoStudio.lastFilmStock").flatMap(AnalogFilmStock.init(rawValue:))

        let vm = BentoCollageViewModel(
            photos: photos,
            albumTitle: albumTitle,
            initialStyle: savedStyle,
            initialTheme: savedTheme,
            initialAspect: savedAspect,
            initialFilmStock: savedStock,
            maxPreviewDimension: 1000,
            maxExportDimension: 2048,
            imageFetcher: { assetId in
                await Self.loadCGImage(
                    assetId: assetId,
                    fileCreatedAt: byId[assetId]?.fileCreatedAt,
                    apiClient: apiClient
                )
            }
        )
        vm.onPhotosChanged = onPhotosChanged
        self._viewModel = State(initialValue: vm)
    }

    private var isSideBySide: Bool {
        horizontalSizeClass == .regular || verticalSizeClass == .compact
    }

    private var isKeyboardEditing: Bool {
        textFocus != nil
    }

    private var visibleDockTabs: [DockTab] {
        if viewModel.photos.count <= 1 && !viewModel.canUndoRemoval {
            return [.style, .look, .format, .text]
        }
        return DockTab.allCases
    }

    var body: some View {
        NavigationStack {
            Group {
                if isSideBySide {
                    HStack(spacing: 0) {
                        VStack(spacing: 8) {
                            previewStage
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            stageMicroBar
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)

                        Divider()

                        VStack(spacing: 0) {
                            activeToolTray
                                .frame(maxHeight: .infinity)
                            Divider()
                            bottomDock
                        }
                        .frame(width: 340)
                        .background(Color(.secondarySystemGroupedBackground))
                    }
                } else {
                    VStack(spacing: 0) {
                        previewStage
                            .frame(maxWidth: .infinity, maxHeight: isKeyboardEditing ? 155 : .infinity)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)

                        if !isKeyboardEditing {
                            stageMicroBar
                                .padding(.horizontal, 14)
                        }

                        Divider()

                        activeToolTray
                            .frame(height: isKeyboardEditing ? nil : 156)
                            .frame(maxHeight: isKeyboardEditing ? .infinity : 156)
                            .background(Color(.secondarySystemGroupedBackground))

                        if !isKeyboardEditing {
                            Divider()
                            bottomDock
                        }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 36, height: 36)
                    }
                    .accessibilityLabel("Schließen")
                }

                ToolbarItem(placement: .principal) {
                    if viewModel.isLoadingImages {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("\(viewModel.loadedCount)/\(viewModel.photos.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else if viewModel.canUndoRemoval {
                        Button {
                            performUndo()
                        } label: {
                            Label("Rückgängig", systemImage: "arrow.uturn.backward")
                                .font(.subheadline.weight(.medium))
                        }
                    } else {
                        Text(viewModel.photos.count == 1 ? "Foto-Studio" : "Bento & Studio")
                            .font(.subheadline.weight(.semibold))
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if viewModel.config.style != .carousel {
                        Menu {
                            Button {
                                Task { await copyToPasteboard() }
                            } label: {
                                Label(copiedFeedback ? "Kopiert" : "Bild kopieren", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                            }

                            Button {
                                Task { await exportToFile() }
                            } label: {
                                Label("Als Datei sichern…", systemImage: "folder")
                            }

                            Divider()

                            Button {
                                viewModel.resetMetadata()
                            } label: {
                                Label("Angaben zurücksetzen", systemImage: "arrow.counterclockwise")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.body)
                                .frame(width: 36, height: 36)
                        }
                        .disabled(isExporting)
                        .accessibilityLabel("Weitere Aktionen")
                    }

                    Button {
                        Task { await shareDesign() }
                    } label: {
                        Group {
                            if isExporting {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Text(viewModel.config.style == .carousel ? "\(viewModel.config.carouselSlides) Slides" : "Teilen")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Self.primaryCTA, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(isExporting)
                }

                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Fertig") {
                        textFocus = nil
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(Marke.akzent)
        .task {
            await viewModel.loadImagesIfNeeded()
        }
        .onChange(of: viewModel.config) { _, newConfig in
            lastStyleRaw = newConfig.style.rawValue
            lastThemeRaw = newConfig.theme.rawValue
            lastAspectRaw = newConfig.aspect.rawValue
            lastFilmStockRaw = newConfig.filmStock.rawValue
        }
        .onChange(of: viewModel.photos.count) { _, newCount in
            if newCount <= 1 && !viewModel.canUndoRemoval && activeTab == .photos {
                activeTab = .style
            }
        }
        .sheet(item: $teilenItem, onDismiss: {
            if let dir = pendingCleanupTempDir {
                try? FileManager.default.removeItem(at: dir)
                pendingCleanupTempDir = nil
            }
        }) { item in
            if item.urls.count == 1, let first = item.urls.first {
                PhoneTeilenBlatt(url: first)
            } else {
                PhoneTeilenBlatt(urls: item.urls)
            }
        }
        .fileExporter(
            isPresented: $zeigtDateiExport,
            document: exportDocument,
            contentType: .jpeg,
            defaultFilename: BentoCollageRenderer.suggestedFilename(metadata: viewModel.config.metadata, fileExtension: "jpg")
        ) { result in
            if case .failure(let error) = result {
                errorMessage = error.localizedDescription
            }
            exportDocument = nil
        }
        .alert("Fehler", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Fixierte Live-Bühne

    private var previewStage: some View {
        Group {
            if let cgImage = viewModel.previewImage, let layout = viewModel.lastLayout {
                if viewModel.config.style == .carousel {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Image(decorative: cgImage, scale: 1.0)
                            .resizable()
                            .aspectRatio(CGFloat(cgImage.width) / max(1, CGFloat(cgImage.height)), contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                    }
                } else {
                    let aspect = layout.canvasSize.width / max(1, layout.canvasSize.height)
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(aspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
                        .overlay {
                            GeometryReader { geo in
                                let scaleX = geo.size.width / max(1, layout.canvasSize.width)
                                let scaleY = geo.size.height / max(1, layout.canvasSize.height)

                                ZStack(alignment: .topLeading) {
                                    if let activeIdx = cropEditingSlotIndex ?? viewModel.selectedSlotForSwap,
                                       layout.slotRects.indices.contains(activeIdx) {
                                        let rect = layout.slotRects[activeIdx]
                                        let angle = layout.slotAngles.indices.contains(activeIdx) ? layout.slotAngles[activeIdx] : 0
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(cropEditingSlotIndex != nil ? Self.primaryCTA : Marke.akzent, lineWidth: 3)
                                            .frame(width: rect.width * scaleX, height: rect.height * scaleY)
                                            .rotationEffect(.radians(angle))
                                            .offset(x: rect.minX * scaleX, y: rect.minY * scaleY)
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { location in
                                    let canvasPoint = CGPoint(
                                        x: location.x / max(0.001, scaleX),
                                        y: location.y / max(0.001, scaleY)
                                    )
                                    if let idx = BentoLayoutEngine.slotIndex(at: canvasPoint, in: layout) {
                                        enterCropMode(for: idx)
                                    }
                                }
                                .onTapGesture { location in
                                    if isKeyboardEditing {
                                        textFocus = nil
                                        return
                                    }
                                    if cropEditingSlotIndex != nil {
                                        cropEditingSlotIndex = nil
                                        return
                                    }
                                    let canvasPoint = CGPoint(
                                        x: location.x / max(0.001, scaleX),
                                        y: location.y / max(0.001, scaleY)
                                    )
                                    if let headerRect = layout.headerRect, headerRect.contains(canvasPoint) {
                                        activeTab = .text
                                        textFocus = .title
                                    } else if let idx = BentoLayoutEngine.slotIndex(at: canvasPoint, in: layout) {
                                        if viewModel.config.style.isSinglePhotoFocus {
                                            viewModel.selectedSlotForSwap = (viewModel.selectedSlotForSwap == idx) ? nil : idx
                                        } else {
                                            viewModel.handleSlotTap(index: idx)
                                        }
                                    } else {
                                        viewModel.selectedSlotForSwap = nil
                                    }
                                }
                                .gesture(cropDragGesture(geoSize: geo.size))
                                .simultaneousGesture(cropPinchGesture())
                            }
                        }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func cropDragGesture(geoSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard let cropIdx = cropEditingSlotIndex,
                      viewModel.photos.indices.contains(cropIdx) else { return }
                let photo = viewModel.photos[cropIdx]
                let base = panStartCrop ?? viewModel.crop(for: photo.id)
                if panStartCrop == nil {
                    panStartCrop = base
                }
                let normDX = Double(value.translation.width / max(80, geoSize.width * 0.45))
                let normDY = Double(value.translation.height / max(80, geoSize.height * 0.45))
                viewModel.updateCrop(
                    for: photo.id,
                    offsetX: base.offsetX + normDX,
                    offsetY: base.offsetY + normDY,
                    zoom: base.zoom
                )
            }
            .onEnded { _ in
                panStartCrop = nil
            }
    }

    private func cropPinchGesture() -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard let cropIdx = cropEditingSlotIndex,
                      viewModel.photos.indices.contains(cropIdx) else { return }
                let photo = viewModel.photos[cropIdx]
                let baseZoom = pinchBaseZoom ?? viewModel.crop(for: photo.id).zoom
                if pinchBaseZoom == nil {
                    pinchBaseZoom = baseZoom
                }
                viewModel.updateCropZoom(for: photo.id, zoom: baseZoom * Double(value.magnification))
            }
            .onEnded { _ in
                pinchBaseZoom = nil
            }
    }

    // MARK: - Stage-Micro-Bar (Varianten-Pills + Undo-Toast)

    private var stageMicroBar: some View {
        HStack(spacing: 8) {
            if viewModel.variantCount > 1 {
                HStack(spacing: 4) {
                    Text("Variante")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(0..<viewModel.variantCount, id: \.self) { idx in
                        let active = (viewModel.config.layoutVariant % viewModel.variantCount) == idx
                        Button {
                            viewModel.config.layoutVariant = idx
                        } label: {
                            Text("\(idx + 1)")
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .frame(minWidth: 32, minHeight: 28)
                                .background(
                                    active ? Marke.akzent.opacity(0.20) : Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(active ? Marke.akzent : Color.primary.opacity(0.10), lineWidth: active ? 1.5 : 1)
                                )
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Variante \(idx + 1) von \(viewModel.variantCount)")
                    }
                }
            }

            Spacer(minLength: 4)

            if showUndoToast && viewModel.canUndoRemoval {
                Button {
                    performUndo()
                } label: {
                    Label("Foto entfernt · Rückgängig", systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                        .overlay(Capsule().stroke(Marke.akzent, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            } else if cropEditingSlotIndex != nil {
                Text("Ziehen & Pinchen für Ausschnitt")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if viewModel.config.style == .carousel {
                Text("\(viewModel.config.carouselSlides) Slides (4:5)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if viewModel.selectedSlotForSwap != nil && !viewModel.config.style.isSinglePhotoFocus {
                Text("Zweites Foto zum Tauschen antippen")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 38)
    }

    // MARK: - Festes Tool-Tray (Slot-/Crop-Kontext oder aktiver Tab)

    @ViewBuilder
    private var activeToolTray: some View {
        if let cropIdx = cropEditingSlotIndex, viewModel.photos.indices.contains(cropIdx) {
            cropModeTray(for: viewModel.photos[cropIdx], index: cropIdx)
        } else if let selectedIdx = viewModel.selectedSlotForSwap,
                  viewModel.photos.indices.contains(selectedIdx),
                  activeTab != .text {
            selectedSlotTray(index: selectedIdx)
        } else {
            switch activeTab {
            case .style:
                styleTray
            case .look:
                lookTray
            case .format:
                formatTray
            case .text:
                textTray
            case .photos:
                photosTray
            }
        }
    }

    private func selectedSlotTray(index: Int) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text(index == 0 ? "Hero-Foto (★ 1)" : "Foto \(index + 1) gewählt")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Fertig") {
                    viewModel.selectedSlotForSwap = nil
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 36)
            }

            HStack(spacing: 10) {
                if index != 0 {
                    Button {
                        viewModel.makeHero(index: index)
                    } label: {
                        Label("Als Hero", systemImage: "star.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Marke.akzent.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Marke.akzent, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    enterCropMode(for: index)
                } label: {
                    Label("Ausschnitt", systemImage: "crop")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)

                if viewModel.canRemovePhoto {
                    Button(role: .destructive) {
                        removePhotoWithToast(at: index)
                    } label: {
                        Label("Entfernen", systemImage: "trash")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func cropModeTray(for photo: BentoPhotoInput, index: Int) -> some View {
        let current = viewModel.crop(for: photo.id)
        return VStack(spacing: 10) {
            HStack {
                Text("Ausschnitt · Foto \(index + 1)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !current.isIdentity {
                    Button("Zurücksetzen") {
                        viewModel.resetCrop(for: photo.id)
                    }
                    .font(.caption.weight(.medium))
                }
                Button("Fertig") {
                    cropEditingSlotIndex = nil
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 36)
            }

            HStack(spacing: 10) {
                Image(systemName: "minus.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { viewModel.crop(for: photo.id).zoom },
                        set: { viewModel.updateCropZoom(for: photo.id, zoom: $0) }
                    ),
                    in: 1.0...2.2
                )
                Image(systemName: "plus.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(format: "%.1f×", current.zoom))
                    .font(.caption.monospacedDigit())
                    .frame(width: 36, alignment: .trailing)
            }
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var styleTray: some View {
        let isSingle = viewModel.photos.count == 1
        return VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if isSingle {
                        ForEach(BentoDesignStyle.heroStyles) { style in
                            mobileStyleCard(style)
                        }
                        Divider().frame(height: 52).padding(.horizontal, 2)
                        ForEach([BentoDesignStyle.bento, .carousel]) { style in
                            mobileStyleCard(style)
                        }
                    } else {
                        ForEach(BentoDesignStyle.collageStyles) { style in
                            mobileStyleCard(style)
                        }
                        Divider().frame(height: 52).padding(.horizontal, 2)
                        ForEach(BentoDesignStyle.heroStyles) { style in
                            mobileStyleCard(style)
                        }
                    }
                }
                .padding(.horizontal, 14)
            }

            styleContextualBar
                .padding(.horizontal, 14)
        }
        .padding(.vertical, 10)
    }

    private func mobileStyleCard(_ style: BentoDesignStyle) -> some View {
        let isSelected = viewModel.config.style == style
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                if viewModel.config.style == style && viewModel.variantCount > 1 {
                    viewModel.cycleLayoutVariant()
                } else {
                    viewModel.config.style = style
                }
            }
        } label: {
            VStack(spacing: 4) {
                BentoStyleSchematicView(
                    style: style,
                    isSelected: isSelected,
                    accentColor: Marke.akzent
                )
                Text(style.compactName)
                    .font(.caption2.weight(isSelected ? .bold : .medium))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
            }
            .frame(width: 62, height: 64)
            .background(
                isSelected ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Marke.akzent : Color.primary.opacity(0.10), lineWidth: isSelected ? 1.8 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style.displayName)
    }

    @ViewBuilder
    private var styleContextualBar: some View {
        if viewModel.config.style == .bento {
            HStack(spacing: 6) {
                ForEach(BentoSpacingPreset.allCases) { preset in
                    let active = viewModel.config.spacing == preset
                    Button {
                        viewModel.config.spacing = preset
                    } label: {
                        Text(preset.displayName)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(
                                active ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(active ? Marke.akzent : .clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                }

                if viewModel.hasGPSCoordinates && viewModel.photos.count < BentoCollageLimits.maxPhotos {
                    Button {
                        viewModel.config.metadata.showMapTile.toggle()
                    } label: {
                        Label("Karte", systemImage: viewModel.config.metadata.showMapTile ? "map.fill" : "map")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 36)
                            .background(
                                viewModel.config.metadata.showMapTile ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(viewModel.config.metadata.showMapTile ? Marke.akzent : .clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if viewModel.config.style == .galleryFrame {
            Toggle("EXIF-Daten (Kamera, Blende, ISO)", isOn: $viewModel.config.metadata.showExif)
                .font(.caption.weight(.medium))
                .frame(minHeight: 36)
        } else if viewModel.config.style == .editorialCover {
            Toggle("Titel hinter Vordergrund-Motiv (Depth)", isOn: $viewModel.config.metadata.showDepthTitle)
                .font(.caption.weight(.medium))
                .frame(minHeight: 36)
        } else if viewModel.config.style.isAnalogStyle {
            Text("\(viewModel.config.filmStock.displayName) · Korn: \(viewModel.config.filmFinish.displayName) — Details unter „Look“")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        } else {
            Text(viewModel.config.style.displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        }
    }

    @ViewBuilder
    private var lookTray: some View {
        if viewModel.config.style.supportsThemeStrip {
            VStack(spacing: 12) {
                HStack {
                    Text("Farb-Theme · \(viewModel.config.theme.displayName)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                HStack(spacing: 12) {
                    ForEach(BentoCollageTheme.allCases) { theme in
                        let isSelected = viewModel.config.theme == theme
                        Button {
                            viewModel.config.theme = theme
                        } label: {
                            ZStack {
                                if theme == .adaptive {
                                    Circle()
                                        .fill(AngularGradient(
                                            colors: [.orange, .pink, .purple, .blue, .teal, .orange],
                                            center: .center
                                        ))
                                } else {
                                    Circle()
                                        .fill(Color(
                                            red: theme.backgroundRGB.r,
                                            green: theme.backgroundRGB.g,
                                            blue: theme.backgroundRGB.b
                                        ))
                                }
                                Circle().stroke(Color.primary.opacity(0.25), lineWidth: 1)
                                if theme == .adaptive && !isSelected {
                                    Image(systemName: "sparkles")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                } else if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(theme.isDark || theme == .adaptive ? .white : .black)
                                }
                            }
                            .frame(width: 40, height: 40)
                            .padding(2)
                            .overlay(Circle().stroke(isSelected ? Marke.akzent : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(theme.displayName)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        } else if viewModel.config.style.isAnalogStyle {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(AnalogFilmStock.allCases) { stock in
                        let isSelected = viewModel.config.filmStock == stock
                        Button {
                            viewModel.config.filmStock = stock
                        } label: {
                            Text(stock.displayName)
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(
                                    isSelected ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(isSelected ? Marke.akzent : .clear, lineWidth: 1.5)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 8) {
                    ForEach(AnalogFilmFinish.allCases) { finish in
                        let isSelected = viewModel.config.filmFinish == finish
                        Button {
                            viewModel.config.filmFinish = finish
                        } label: {
                            Text("Korn: \(finish.displayName)")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(
                                    isSelected ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(isSelected ? Marke.akzent : .clear, lineWidth: 1.5)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                if viewModel.config.style != .contactSheet {
                    Toggle("Quartz-Datum ('YY MM DD)", isOn: $viewModel.config.metadata.showDateStamp)
                        .font(.caption.weight(.medium))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        } else {
            VStack(spacing: 10) {
                Text("Kino-Look: Tiefdunkler 2,39:1-Rahmen — Untertitel kannst du direkt unter „Text“ setzen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
    }

    private var formatTray: some View {
        VStack(spacing: 12) {
            if viewModel.config.style == .carousel {
                HStack {
                    Text("Anzahl 4:5-Slides")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                HStack(spacing: 8) {
                    ForEach(BentoCollageLimits.minCarouselSlides...BentoCollageLimits.maxCarouselSlides, id: \.self) { count in
                        let isSelected = viewModel.config.carouselSlides == count
                        Button {
                            viewModel.config.carouselSlides = count
                        } label: {
                            Text("\(count) × 4:5")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(
                                    isSelected ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 12)
                                )
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Marke.akzent : .clear, lineWidth: 1.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                HStack {
                    Text("Seitenverhältnis")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                HStack(spacing: 8) {
                    ForEach(BentoCollageAspect.allCases) { aspect in
                        let isSelected = viewModel.config.aspect == aspect
                        Button {
                            viewModel.config.aspect = aspect
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: aspect.symbolName)
                                    .font(.body)
                                Text(aspect.shortLabel)
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, minHeight: 58)
                            .background(
                                isSelected ? Marke.akzent.opacity(0.18) : Color(.tertiarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 12)
                            )
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Marke.akzent : .clear, lineWidth: 1.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var textTray: some View {
        ScrollView {
            VStack(spacing: 8) {
                HStack {
                    Button(viewModel.isAnyTextVisible ? "Ohne Text" : "Mit Text") {
                        viewModel.setAllTextVisible(!viewModel.isAnyTextVisible)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button("Zurücksetzen") {
                        viewModel.resetMetadata()
                    }
                    .font(.caption)
                }

                mobileTextRow(
                    icon: "textformat",
                    label: "Titel",
                    placeholder: "Titel (z. B. Sushi-Abend)",
                    text: $viewModel.config.metadata.title,
                    isVisible: $viewModel.config.metadata.showTitle,
                    focus: .title
                )

                if viewModel.config.style == .editorialCover || viewModel.config.style == .cinemaStrip {
                    HStack(spacing: 8) {
                        Image(systemName: "text.quote")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                        TextField("Untertitel / Filmzeile", text: $viewModel.config.metadata.subtitle)
                            .textFieldStyle(.roundedBorder)
                            .focused($textFocus, equals: .subtitle)
                    }
                }

                mobileTextRow(
                    icon: "mappin.and.ellipse",
                    label: "Ort",
                    placeholder: "Ort",
                    text: $viewModel.config.metadata.location,
                    isVisible: $viewModel.config.metadata.showLocation,
                    focus: .location
                )

                mobileTextRow(
                    icon: "calendar",
                    label: "Datum",
                    placeholder: "Datum",
                    text: $viewModel.config.metadata.dateText,
                    isVisible: $viewModel.config.metadata.showDate,
                    focus: .date
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func mobileTextRow(
        icon: String,
        label: String,
        placeholder: String,
        text: Binding<String>,
        isVisible: Binding<Bool>,
        focus: TextFocus
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 20)

            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .disabled(!isVisible.wrappedValue)
                .opacity(isVisible.wrappedValue ? 1.0 : 0.5)
                .focused($textFocus, equals: focus)

            Button {
                isVisible.wrappedValue.toggle()
            } label: {
                Image(systemName: isVisible.wrappedValue ? "eye" : "eye.slash")
                    .font(.subheadline)
                    .frame(width: 44, height: 36)
                    .foregroundStyle(isVisible.wrappedValue ? .primary : .secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label) ein-/ausblenden")
        }
    }

    private var photosTray: some View {
        VStack(spacing: 8) {
            HStack {
                Text(viewModel.config.style.isSinglePhotoFocus ? "Antippen wählt neues Hero-Foto · Ziehen sortiert" : "Antippen für Optionen · Ziehen zum Sortieren")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if viewModel.canUndoRemoval {
                    Button("Rückgängig") {
                        performUndo()
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(viewModel.photos.enumerated()), id: \.element.id) { index, photo in
                        let isSelected = viewModel.selectedSlotForSwap == index
                        let isDimmed = viewModel.config.style.isSinglePhotoFocus && index > 0
                        let isDropTarget = dropTargetPhotoId == photo.id && draggingPhotoId != photo.id

                        Button {
                            if viewModel.config.style.isSinglePhotoFocus && index > 0 {
                                viewModel.makeHero(index: index)
                            } else {
                                viewModel.selectedSlotForSwap = (viewModel.selectedSlotForSwap == index) ? nil : index
                            }
                        } label: {
                            ZStack(alignment: .topLeading) {
                                if let cg = viewModel.imagesById[photo.id] {
                                    Image(decorative: cg, scale: 1.0)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    Rectangle().fill(Color(.tertiarySystemFill))
                                }

                                let badge = index == 0 ? "★" : "\(index + 1)"
                                Text(badge)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(isSelected ? Self.primaryCTA : Color.black.opacity(0.65), in: Capsule())
                                    .padding(4)
                            }
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .opacity(isDimmed ? 0.56 : 1.0)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isDropTarget ? Marke.akzent : (isSelected ? Marke.akzent : .clear), lineWidth: 2.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .draggable(photo.id) {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Marke.akzent.opacity(0.35))
                                .frame(width: 54, height: 54)
                                .onAppear { draggingPhotoId = photo.id }
                        }
                        .onDrop(
                            of: [.plainText],
                            delegate: PhoneFilmstripDropDelegate(
                                targetId: photo.id,
                                photos: viewModel.photos,
                                draggingPhotoId: $draggingPhotoId,
                                dropTargetPhotoId: $dropTargetPhotoId,
                                onCommitMove: { from, to in
                                    viewModel.movePhoto(from: from, to: to)
                                }
                            )
                        )
                    }
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.vertical, 10)
    }

    // MARK: - Bottom-Tool-Dock (54 pt)

    private var bottomDock: some View {
        HStack(spacing: 0) {
            ForEach(visibleDockTabs) { tab in
                let isSelected = activeTab == tab && cropEditingSlotIndex == nil && viewModel.selectedSlotForSwap == nil
                Button {
                    cropEditingSlotIndex = nil
                    viewModel.selectedSlotForSwap = nil
                    activeTab = tab
                } label: {
                    VStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 17, weight: isSelected ? .semibold : .regular))
                            if tab == .photos {
                                Text("\(viewModel.photos.count)")
                                    .font(.system(size: 9, weight: .bold))
                                    .monospacedDigit()
                                    .padding(.horizontal, 4)
                                    .background(Color.primary.opacity(0.14), in: Capsule())
                                    .offset(x: 11, y: -4)
                            }
                        }
                        Text(tab.rawValue)
                            .font(.caption2.weight(isSelected ? .semibold : .regular))
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(isSelected ? Marke.akzent : .secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.rawValue)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6)
        .background(.bar)
    }

    // MARK: - Aktionen & Helfer

    private func enterCropMode(for index: Int) {
        viewModel.selectedSlotForSwap = nil
        cropEditingSlotIndex = index
    }

    private func removePhotoWithToast(at index: Int) {
        viewModel.removePhoto(at: index)
        undoToastTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            showUndoToast = true
        }
        undoToastTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                showUndoToast = false
            }
        }
    }

    private func performUndo() {
        undoToastTask?.cancel()
        showUndoToast = false
        viewModel.undoLastRemoval()
    }

    private func shareDesign() async {
        isExporting = true
        defer { isExporting = false }
        do {
            if viewModel.config.style == .carousel {
                let result = try await viewModel.writeTempCarouselJPEGs(quality: 0.92)
                pendingCleanupTempDir = result.tempDir
                teilenItem = PhoneCollageTeilenItem(urls: result.fileURLs, tempDir: result.tempDir)
            } else {
                let result = try await viewModel.writeTempJPEG(quality: 0.92)
                pendingCleanupTempDir = result.tempDir
                teilenItem = PhoneCollageTeilenItem(urls: [result.fileURL], tempDir: result.tempDir)
            }
            onDone()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyToPasteboard() async {
        isExporting = true
        defer { isExporting = false }
        do {
            let data = try await viewModel.exportJPEGData(quality: 0.92)
            if let image = UIImage(data: data) {
                UIPasteboard.general.image = image
                copiedFeedback = true
                try? await Task.sleep(for: .seconds(1.8))
                copiedFeedback = false
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportToFile() async {
        isExporting = true
        defer { isExporting = false }
        do {
            let data = try await viewModel.exportJPEGData(quality: 0.94)
            exportDocument = BentoCollageJPEGDocument(data: data)
            zeigtDateiExport = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Bildlader (Cache → Server-Vorschau)

    private static func loadCGImage(
        assetId: String,
        fileCreatedAt: String?,
        apiClient: ImmichAPIClient
    ) async -> CGImage? {
        if let fileCreatedAt, fileCreatedAt.count >= 7 {
            let monthKey = String(fileCreatedAt.prefix(7))
            for fassung in [OfflineFassung.original, OfflineFassung.vorschau] {
                if let rel = LocalFileCacheManager.existingCachedPath(
                    assetId: assetId,
                    monthKey: monthKey,
                    fassung: fassung
                ) {
                    let fileURL = LocalFileCacheManager.cacheDirectory.appending(path: rel)
                    if let data = try? Data(contentsOf: fileURL),
                       let cg = BentoCollageRenderer.decodeOrientedCGImage(from: data, maxPixelSize: 1400) {
                        return cg
                    }
                }
            }
        }

        guard let data = try? await apiClient.downloadThumbnailData(assetId: assetId, size: .preview) else {
            return nil
        }
        return BentoCollageRenderer.decodeOrientedCGImage(from: data, maxPixelSize: 1400)
    }
}

private struct PhoneFilmstripDropDelegate: DropDelegate {
    let targetId: String
    let photos: [BentoPhotoInput]
    @Binding var draggingPhotoId: String?
    @Binding var dropTargetPhotoId: String?
    let onCommitMove: (Int, Int) -> Void

    func dropEntered(info: DropInfo) {
        if draggingPhotoId != targetId {
            dropTargetPhotoId = targetId
        }
    }

    func dropExited(info: DropInfo) {
        if dropTargetPhotoId == targetId {
            dropTargetPhotoId = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            draggingPhotoId = nil
            dropTargetPhotoId = nil
        }
        guard let sourceId = draggingPhotoId,
              let fromIdx = photos.firstIndex(where: { $0.id == sourceId }),
              let toIdx = photos.firstIndex(where: { $0.id == targetId }),
              fromIdx != toIdx else {
            return false
        }
        onCommitMove(fromIdx, toIdx)
        return true
    }
}
