import SwiftUI
import UIKit

/// Live-Bento- & Studio-Editor innerhalb der `PocketAlbumMessages`-iMessage-Extension.
/// Unterstützt sowohl die kompakte Drawer-Vorschau (`.compact`) als auch das aufgeräumte
/// 4-Tab-Dock im erweiterten Modus (`.expanded`).
struct MessagesBentoCollageEditorView: View {
    private enum EditorTab: String, CaseIterable, Identifiable {
        case style = "Stil"
        case look = "Look"
        case format = "Format"
        case text = "Text"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .style: return "square.grid.2x2"
            case .look: return "paintpalette"
            case .format: return "aspectratio"
            case .text: return "textformat"
            }
        }
    }

    let session: MessagesCollageSession
    let library: MessagesLibrary
    let model: MessagesModel

    @State private var viewModel: BentoCollageViewModel
    @State private var activeTab: EditorTab = .style
    @State private var isSending = false
    @State private var copiedFeedback = false
    @State private var actionError: String?

    private static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.416, blue: 0.584, alpha: 1)
            : UIColor(red: 0.78, green: 0.14, blue: 0.34, alpha: 1)
    })

    private static let primaryCTA = Color(red: 0.78, green: 0.14, blue: 0.34)

    init(session: MessagesCollageSession, library: MessagesLibrary, model: MessagesModel) {
        self.session = session
        self.library = library
        self.model = model
        self._viewModel = State(initialValue: BentoCollageViewModel(
            photos: session.photos,
            albumTitle: session.albumTitle,
            maxPreviewDimension: 860,
            maxExportDimension: 1600,
            imageFetcher: { assetId in
                await library.fetchPreviewCGImage(assetId: assetId, maxPixelSize: 1024)
            }
        ))
    }

    var body: some View {
        Group {
            if !model.isExpanded {
                compactDrawerView
            } else {
                expandedEditorView
            }
        }
        .tint(Self.accent)
        .task(id: session.id) {
            await viewModel.loadImagesIfNeeded()
        }
        .alert("Hinweis", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: {
            Text(verbatim: actionError ?? "")
        }
    }

    // MARK: - Kompakter iMessage-Drawer Fallback (~260 pt)

    private var compactDrawerView: some View {
        HStack(spacing: 14) {
            if let cgImage = viewModel.previewImage {
                let aspect = CGFloat(cgImage.width) / max(1, CGFloat(cgImage.height))
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .aspectRatio(aspect, contentMode: .fit)
                    .frame(maxHeight: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
            } else {
                ProgressView()
                    .frame(width: 120, height: 150)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: viewModel.config.style.displayName)
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: "\(viewModel.photos.count) Foto\(viewModel.photos.count == 1 ? "" : "s") · \(viewModel.config.aspect.shortLabel)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                Button {
                    model.host?.requestPresentationStyle(expanded: true)
                } label: {
                    Label("Bearbeiten", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    Task { await sendInMessages() }
                } label: {
                    Label(isSending ? "Sende…" : "Einfügen", systemImage: "arrow.up.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Self.primaryCTA)
                .disabled(isSending)
            }
        }
        .padding(14)
    }

    // MARK: - Erweiterter iMessage-Editor

    private var expandedEditorView: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            previewStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 14)
                .padding(.top, 8)

            microBar
                .padding(.horizontal, 14)

            Divider()

            activeTray
                .frame(height: 142)
                .background(Color(.secondarySystemGroupedBackground))

            Divider()

            dockBar
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button {
                model.closeCollageEditor()
            } label: {
                Label("Fotos", systemImage: "chevron.left")
                    .font(.subheadline.weight(.semibold))
            }

            Spacer()

            if viewModel.canUndoRemoval {
                Button {
                    viewModel.undoLastRemoval()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 36, height: 32)
                }
                .accessibilityLabel("Rückgängig")
            }

            Menu {
                Button {
                    Task { await copyCollage() }
                } label: {
                    Label(copiedFeedback ? "Kopiert" : "Kopieren", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                }
                Button {
                    viewModel.resetMetadata()
                } label: {
                    Label("Angaben zurücksetzen", systemImage: "arrow.counterclockwise")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 36, height: 32)
            }

            Button {
                Task { await sendInMessages() }
            } label: {
                HStack(spacing: 4) {
                    if isSending {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Text(verbatim: "Einfügen")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Self.primaryCTA, in: Capsule())
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(isSending)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var previewStage: some View {
        Group {
            if let cgImage = viewModel.previewImage, let layout = viewModel.lastLayout {
                let aspect = layout.canvasSize.width / max(1, layout.canvasSize.height)
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .aspectRatio(aspect, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                    .overlay {
                        GeometryReader { geo in
                            let scaleX = geo.size.width / max(1, layout.canvasSize.width)
                            let scaleY = geo.size.height / max(1, layout.canvasSize.height)

                            ZStack(alignment: .topLeading) {
                                if let selectedIdx = viewModel.selectedSlotForSwap,
                                   layout.slotRects.indices.contains(selectedIdx) {
                                    let rect = layout.slotRects[selectedIdx]
                                    let angle = layout.slotAngles.indices.contains(selectedIdx) ? layout.slotAngles[selectedIdx] : 0
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(Self.accent, lineWidth: 3)
                                        .frame(width: rect.width * scaleX, height: rect.height * scaleY)
                                        .rotationEffect(.radians(angle))
                                        .offset(x: rect.minX * scaleX, y: rect.minY * scaleY)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .contentShape(Rectangle())
                            .onTapGesture { location in
                                let canvasPoint = CGPoint(
                                    x: location.x / max(0.001, scaleX),
                                    y: location.y / max(0.001, scaleY)
                                )
                                if let idx = BentoLayoutEngine.slotIndex(at: canvasPoint, in: layout) {
                                    viewModel.handleSlotTap(index: idx)
                                } else {
                                    viewModel.selectedSlotForSwap = nil
                                }
                            }
                        }
                    }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var microBar: some View {
        HStack(spacing: 8) {
            if viewModel.isLoadingImages {
                ProgressView().controlSize(.small)
                Text(verbatim: "\(viewModel.loadedCount)/\(viewModel.photos.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if let idx = viewModel.selectedSlotForSwap {
                Text(verbatim: "Foto \(idx + 1)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.accent)
                if idx != 0 {
                    Button("★ Hero") {
                        viewModel.makeHero(index: idx)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if viewModel.canRemovePhoto {
                    Button(role: .destructive) {
                        viewModel.removePhoto(at: idx)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                Button("Fertig") {
                    viewModel.selectedSlotForSwap = nil
                }
                .font(.caption)
                .buttonStyle(.borderless)
            } else if viewModel.variantCount > 1 {
                let names = viewModel.variantNames
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(0..<viewModel.variantCount, id: \.self) { idx in
                            let active = (viewModel.config.layoutVariant % viewModel.variantCount) == idx
                            let name = idx < names.count ? names[idx] : "\(idx + 1)"
                            Button {
                                viewModel.config.layoutVariant = idx
                            } label: {
                                Text(verbatim: name)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 26)
                                    .background(
                                        active ? Self.accent.opacity(0.18) : Color(.secondarySystemBackground),
                                        in: Capsule()
                                    )
                                    .overlay(Capsule().stroke(active ? Self.accent : .clear, lineWidth: 1.5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            Button {
                viewModel.shuffleLook()
            } label: {
                Image(systemName: "shuffle")
                    .font(.caption.weight(.semibold))
                    .frame(width: 28, height: 26)
                    .background(Color(.secondarySystemBackground), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(height: 36)
    }

    @ViewBuilder
    private var activeTray: some View {
        switch activeTab {
        case .style:
            let styles = viewModel.availableStyles.filter { $0 != .carousel }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(styles) { style in
                        let isSelected = viewModel.config.style == style
                        Button {
                            viewModel.config.style = style
                        } label: {
                            VStack(spacing: 4) {
                                BentoStyleSchematicView(
                                    style: style,
                                    isSelected: isSelected,
                                    accentColor: Self.accent
                                )
                                Text(verbatim: style.compactName)
                                    .font(.caption2.weight(isSelected ? .bold : .medium))
                                    .lineLimit(1)
                            }
                            .frame(width: 60, height: 62)
                            .background(
                                isSelected ? Self.accent.opacity(0.18) : Color(.tertiarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isSelected ? Self.accent : Color.primary.opacity(0.10), lineWidth: isSelected ? 1.6 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

        case .look:
            if viewModel.config.style.supportsThemeStrip {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(BentoCollageTheme.allCases) { theme in
                            let isSelected = viewModel.config.theme == theme
                            Button {
                                viewModel.config.theme = theme
                            } label: {
                                VStack(spacing: 4) {
                                Circle()
                                    .fill(theme == .adaptiveDark
                                        ? Color(red: 0.12, green: 0.11, blue: 0.22)
                                        : Color(
                                            red: theme.backgroundRGB.r,
                                            green: theme.backgroundRGB.g,
                                            blue: theme.backgroundRGB.b
                                        ))
                                        .overlay(Circle().stroke(Color.primary.opacity(0.24), lineWidth: 1))
                                        .frame(width: 34, height: 34)
                                        .overlay(
                                            Circle().stroke(isSelected ? Self.accent : .clear, lineWidth: 2)
                                        )
                                    Text(verbatim: theme.displayName)
                                        .font(.caption2)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                }
            } else {
                HStack(spacing: 8) {
                    ForEach(AnalogFilmStock.allCases) { stock in
                        let isSelected = viewModel.config.filmStock == stock
                        Button {
                            viewModel.config.filmStock = stock
                        } label: {
                            Text(verbatim: stock.displayName)
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(
                                    isSelected ? Self.accent.opacity(0.18) : Color(.tertiarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(isSelected ? Self.accent : .clear, lineWidth: 1.5))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14)
            }

        case .format:
            HStack(spacing: 8) {
                ForEach(BentoCollageAspect.allCases) { aspect in
                    let isSelected = viewModel.config.aspect == aspect
                    Button {
                        viewModel.config.aspect = aspect
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: aspect.symbolName)
                            Text(verbatim: aspect.shortLabel)
                                .font(.caption.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(
                            isSelected ? Self.accent.opacity(0.18) : Color(.tertiarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(isSelected ? Self.accent : .clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)

        case .text:
            ScrollView {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("Titel (z. B. Sushi-Abend)", text: $viewModel.config.metadata.title)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            viewModel.config.metadata.showTitle.toggle()
                        } label: {
                            Image(systemName: viewModel.config.metadata.showTitle ? "eye" : "eye.slash")
                                .frame(width: 36, height: 32)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 8) {
                        TextField("Ort", text: $viewModel.config.metadata.location)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            viewModel.config.metadata.showLocation.toggle()
                        } label: {
                            Image(systemName: viewModel.config.metadata.showLocation ? "eye" : "eye.slash")
                                .frame(width: 36, height: 32)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 8) {
                        TextField("Datum", text: $viewModel.config.metadata.dateText)
                            .textFieldStyle(.roundedBorder)
                        Button {
                            viewModel.config.metadata.showDate.toggle()
                        } label: {
                            Image(systemName: viewModel.config.metadata.showDate ? "eye" : "eye.slash")
                                .frame(width: 36, height: 32)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var dockBar: some View {
        HStack(spacing: 0) {
            ForEach(EditorTab.allCases) { tab in
                let isSelected = activeTab == tab
                Button {
                    activeTab = tab
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                        Text(verbatim: tab.rawValue)
                            .font(.caption2.weight(isSelected ? .semibold : .regular))
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(isSelected ? Self.accent : .secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(.bar)
    }

    private func copyCollage() async {
        do {
            let data = try await viewModel.exportJPEGData(quality: 0.92)
            if let image = UIImage(data: data) {
                UIPasteboard.general.image = image
                copiedFeedback = true
                try? await Task.sleep(for: .seconds(1.8))
                copiedFeedback = false
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func sendInMessages() async {
        isSending = true
        defer { isSending = false }
        do {
            let result = try await viewModel.writeTempJPEG(quality: 0.92)
            defer { try? FileManager.default.removeItem(at: result.tempDir) }
            try await model.insertCollageFile(at: result.fileURL, filename: result.filename)
        } catch {
            actionError = error.localizedDescription
        }
    }
}
