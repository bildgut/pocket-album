import SwiftUI

private enum MessagesBrand {
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.416, blue: 0.584, alpha: 1)
            : UIColor(red: 1.0, green: 0.239, blue: 0.467, alpha: 1)
    })
}

struct MessagesPickerView: View {
    @Bindable var model: MessagesModel

    var body: some View {
        content
            .tint(MessagesBrand.accent)
            .alert("Medium konnte nicht eingefügt werden", isPresented: problemBinding) {
                Button("OK") { model.problem = nil }
            } message: {
                Text(verbatim: model.problem ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unconfigured(let sessionEnded):
            MessagesUnconfiguredView(sessionEnded: sessionEnded) {
                model.openHostApp()
            }
        case .ready(let library):
            if let session = model.activeCollageSession {
                MessagesBentoCollageEditorView(session: session, library: library, model: model)
                    .id(session.id)
            } else if model.isExpanded {
                ExpandedMessagesPickerView(model: model, library: library)
                    .id(ObjectIdentifier(library))
            } else {
                CompactMessagesPickerView(model: model, library: library)
                    .id(ObjectIdentifier(library))
            }
        }
    }

    private var problemBinding: Binding<Bool> {
        Binding(
            get: { model.problem != nil },
            set: { isShown in
                if !isShown { model.problem = nil }
            }
        )
    }
}

// MARK: - Kompakt-Ansicht (unter der Konversation)

private struct CompactMessagesPickerView: View {
    let model: MessagesModel
    let library: MessagesLibrary

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text(verbatim: "Zuletzt")
                    .font(.headline)
                Spacer()
                CollageModeToggle(model: model)
                OriginalFormatToggle(model: model)
                Button("Alben", systemImage: "rectangle.stack") {
                    model.section = .albums
                    model.expand(searching: false)
                }
                Button("Suchen", systemImage: "magnifyingglass") {
                    model.expand(searching: true)
                }
            }
            .labelStyle(.iconOnly)
            .imageScale(.large)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            MessagesPhotoGridView(
                feed: library.recents,
                model: model,
                thumbnails: library.thumbnails,
                emptyMessage: "Keine Fotos vorhanden",
                albumTitle: nil
            )
        }
    }
}

// MARK: - Erweiterte Ansicht (Vollbild über der Konversation)

private struct ExpandedMessagesPickerView: View {
    @Bindable var model: MessagesModel
    let library: MessagesLibrary
    @State private var query = ""
    @State private var searchFieldActive = false

    var body: some View {
        NavigationStack {
            activeContent
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Picker("Bereich", selection: $model.section) {
                            ForEach(MessagesPickerSection.allCases) { section in
                                Text(verbatim: section.title).tag(section)
                            }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        CollageModeToggle(model: model)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        OriginalFormatToggle(model: model)
                    }
                }
                .searchable(
                    text: $query,
                    isPresented: $searchFieldActive,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text(verbatim: "Mediathek durchsuchen")
                )
                .onSubmit(of: .search) {
                    library.startSearch(query: query)
                }
                .onChange(of: query) {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        library.clearSearch()
                    }
                }
                .navigationDestination(for: MessagesAlbum.self) { album in
                    MessagesAlbumPhotosView(album: album, model: model, library: library)
                }
        }
        .onAppear {
            if model.searchRequested {
                searchFieldActive = true
                model.searchRequested = false
            }
        }
    }

    @ViewBuilder
    private var activeContent: some View {
        if let searchFeed = library.searchFeed {
            MessagesPhotoGridView(
                feed: searchFeed,
                model: model,
                thumbnails: library.thumbnails,
                emptyMessage: "Keine Treffer"
            )
            .id(ObjectIdentifier(searchFeed))
        } else {
            switch model.section {
            case .recents:
                MessagesPhotoGridView(
                    feed: library.recents,
                    model: model,
                    thumbnails: library.thumbnails,
                    emptyMessage: "Keine Fotos vorhanden"
                )
            case .favorites:
                MessagesPhotoGridView(
                    feed: library.favorites,
                    model: model,
                    thumbnails: library.thumbnails,
                    emptyMessage: "Keine Favoriten"
                )
            case .albums:
                MessagesAlbumsGridView(library: library)
            }
        }
    }
}

// MARK: - Album-Detailansicht

private struct MessagesAlbumPhotosView: View {
    let album: MessagesAlbum
    let model: MessagesModel
    let library: MessagesLibrary
    @State private var feed: MessagesPhotoFeed?

    var body: some View {
        Group {
            if let feed {
                MessagesPhotoGridView(
                    feed: feed,
                    model: model,
                    thumbnails: library.thumbnails,
                    emptyMessage: "Keine Fotos im Album",
                    albumTitle: album.albumName
                )
            } else {
                ProgressView()
            }
        }
        .navigationTitle(Text(verbatim: album.albumName))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if feed == nil {
                feed = library.feed(for: album)
            }
        }
    }
}

// MARK: - Foto-Raster

private struct MessagesPhotoGridView: View {
    let feed: MessagesPhotoFeed
    let model: MessagesModel
    let thumbnails: MessagesThumbnailLoader
    let emptyMessage: String
    var albumTitle: String? = nil
    @Environment(\.displayScale) private var displayScale

    private static let spacing: CGFloat = 2

    var body: some View {
        GeometryReader { geometry in
            let columns = max(4, Int(geometry.size.width / 100))
            let side = ((geometry.size.width - Self.spacing * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
            ScrollView {
                LazyVStack(spacing: 0) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(side), spacing: Self.spacing), count: columns),
                        spacing: Self.spacing
                    ) {
                        ForEach(feed.photos) { asset in
                            MessagesPhotoTileView(
                                asset: asset,
                                side: side,
                                maxPixelSize: max(1, Int(side * displayScale)),
                                thumbnails: thumbnails,
                                model: model
                            )
                        }
                    }
                    footer
                        .task(id: feed.photos.count) {
                            await feed.loadMore()
                        }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.isCollageMode {
                HStack(spacing: 12) {
                    Text(verbatim: "\(model.collageSelectedIds.count)/\(BentoCollageLimits.maxPhotos) gewählt")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button {
                        model.openCollageEditor(albumTitle: albumTitle)
                    } label: {
                        Label("Bento-Collage", systemImage: "rectangle.3.group")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.collageSelectedIds.count < BentoCollageLimits.minPhotos)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
        .overlay {
            if feed.photos.isEmpty, feed.reachedEnd, feed.problem == nil {
                ContentUnavailableView(
                    emptyMessage,
                    systemImage: "photo.on.rectangle"
                )
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if feed.isLoading {
                ProgressView()
            } else if let problem = feed.problem {
                Text(verbatim: problem)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Erneut laden") {
                    Task { await feed.loadMore() }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 56)
    }
}

private struct MessagesPhotoTileView: View {
    let asset: MessagesAsset
    let side: CGFloat
    let maxPixelSize: Int
    let thumbnails: MessagesThumbnailLoader
    let model: MessagesModel

    @State private var image: UIImage?
    @State private var placeholder: UIImage?

    var body: some View {
        let collageNummer = model.isCollageMode ? model.collageNumber(for: asset.id) : nil
        Button {
            if model.isCollageMode {
                model.toggleCollageSelection(asset)
            } else {
                model.send(asset, original: model.sendsOriginals)
            }
        } label: {
            Rectangle()
                .fill(.quaternary)
                .frame(width: side, height: side)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else if let placeholder {
                        Image(uiImage: placeholder)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .opacity((model.isCollageMode && !asset.isImage) ? 0.35 : 1.0)
                .overlay {
                    if model.isCollageMode, collageNummer != nil {
                        Color.black.opacity(0.18)
                    } else if model.sendingAssetIds.contains(asset.id) {
                        Color.black.opacity(0.35)
                        ProgressView()
                            .tint(.white)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if model.isCollageMode && asset.isImage {
                        if let nummer = collageNummer {
                            Text(verbatim: "\(nummer)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(MessagesBrand.accent, in: Circle())
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                                .padding(4)
                        } else {
                            Circle()
                                .stroke(.white.opacity(0.85), lineWidth: 1.5)
                                .background(Circle().fill(.black.opacity(0.18)))
                                .frame(width: 20, height: 20)
                                .padding(5)
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !model.isCollageMode, model.inFieldAssetId == asset.id {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, MessagesBrand.accent)
                            .font(.system(size: min(22, side / 4)))
                            .background(Circle().fill(.white).padding(2))
                            .padding(4)
                    }
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "Foto"))
        .accessibilityIdentifier("messages.picker.photo")
        .task(id: "\(asset.id)-\(maxPixelSize)") {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        if let cached = thumbnails.cachedImage(for: asset.id, maxPixelSize: maxPixelSize) {
            image = cached
            placeholder = nil
            return
        }
        if placeholder == nil, let hash = asset.thumbhash {
            placeholder = thumbnails.placeholder(for: hash)
        }
        let loaded = await thumbnails.thumbnail(for: asset.id, maxPixelSize: maxPixelSize)
        guard !Task.isCancelled, let loaded else { return }
        image = loaded
        placeholder = nil
    }
}

// MARK: - Alben-Raster

private struct MessagesAlbumsGridView: View {
    let library: MessagesLibrary
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let margin: CGFloat = 16
            let gap: CGFloat = 12
            let columns = max(2, Int((geometry.size.width - margin * 2) / 160))
            let side = ((geometry.size.width - margin * 2 - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(side), spacing: gap, alignment: .top), count: columns),
                    spacing: 16
                ) {
                    ForEach(library.albums ?? []) { album in
                        NavigationLink(value: album) {
                            MessagesAlbumCoverView(
                                album: album,
                                side: side,
                                maxPixelSize: max(1, Int(side * displayScale)),
                                thumbnails: library.thumbnails
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("messages.picker.album")
                    }
                }
                .padding(margin)
            }
        }
        .overlay {
            if let problem = library.albumsProblem {
                ContentUnavailableView {
                    Label("Alben nicht ladbar", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: problem)
                }
            } else if library.albums?.isEmpty == true {
                ContentUnavailableView("Keine Alben vorhanden", systemImage: "rectangle.stack")
            } else if library.albums == nil {
                ProgressView()
            }
        }
        .task {
            await library.loadAlbums()
        }
    }
}

private struct MessagesAlbumCoverView: View {
    let album: MessagesAlbum
    let side: CGFloat
    let maxPixelSize: Int
    let thumbnails: MessagesThumbnailLoader
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            RoundedRectangle(cornerRadius: 8)
                .fill(.quaternary)
                .frame(width: side, height: side)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipShape(.rect(cornerRadius: 8))
                .padding(.bottom, 4)

            Text(verbatim: album.albumName)
                .font(.subheadline)
                .lineLimit(1)

            if let count = album.assetCount {
                Text(count, format: .number)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: side, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: "\(album.albumThumbnailAssetId ?? "")-\(maxPixelSize)") {
            guard let coverId = album.albumThumbnailAssetId else { return }
            if let cached = thumbnails.cachedImage(for: coverId, maxPixelSize: maxPixelSize) {
                image = cached
                return
            }
            image = await thumbnails.thumbnail(for: coverId, maxPixelSize: maxPixelSize)
        }
    }
}

// MARK: - Nicht verbunden & Format-Schalter

private struct MessagesUnconfiguredView: View {
    let sessionEnded: Bool
    let openHostApp: () -> Void

    private var messageText: String {
        if sessionEnded {
            return "Die Sitzung auf dem Immich-Server ist abgelaufen. Öffne Pocket Album und melde dich erneut an."
        }
        return "Öffne Pocket Album und verbinde dich mit deinem Immich-Server, um Fotos direkt hier in Nachrichten zu teilen."
    }

    var body: some View {
        ContentUnavailableView {
            Label(
                sessionEnded ? "Erneut anmelden" : "Nicht verbunden",
                systemImage: "person.crop.circle.badge.questionmark"
            )
        } description: {
            Text(verbatim: messageText)
        } actions: {
            if Bundle.main.object(forInfoDictionaryKey: "HostAppURLScheme") as? String != nil {
                Button("Pocket Album öffnen", action: openHostApp)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct CollageModeToggle: View {
    @Bindable var model: MessagesModel

    var body: some View {
        Button {
            model.toggleCollageMode()
        } label: {
            Label(model.isCollageMode ? "Fertig" : "Collage", systemImage: "rectangle.3.group")
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(model.isCollageMode ? MessagesBrand.accent : .secondary)
        .font(.subheadline.weight(.semibold))
        .imageScale(.medium)
    }
}

private struct OriginalFormatToggle: View {
    @Bindable var model: MessagesModel

    var body: some View {
        Toggle(isOn: $model.sendsOriginals) {
            Label("Original", systemImage: "photo.badge.arrow.down")
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .fixedSize()
        }
        .toggleStyle(.button)
        .buttonBorderShape(.capsule)
        .font(.subheadline.weight(.semibold))
        .imageScale(.medium)
        .accessibilityHint(Text(verbatim: "Sendet Fotos in voller Originalgröße statt einer Vorschau."))
        .accessibilityIdentifier("messages.picker.original")
    }
}
