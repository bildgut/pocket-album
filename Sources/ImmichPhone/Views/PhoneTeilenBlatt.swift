import SwiftUI
import UIKit

/// Das System-Teilenblatt auf Basis von Wave-1 `PhonePromiseShare`.
///
/// Unterstützt sowohl einzelne URLs (`PhoneTeilenBlatt(url:)`, etwa für fertige Shared Links)
/// als auch vollständige Promise-Inhalte (`PhoneTeilenBlatt(content:)`), die erst nach
/// Zielauswahl laden und dabei ohne Vorab-Download auskommen.
struct PhoneTeilenBlatt: UIViewControllerRepresentable {
    let content: PhonePromiseShareContent?
    let url: URL?
    let urls: [URL]?
    var onClose: ((Bool) -> Void)?

    init(url: URL, onClose: ((Bool) -> Void)? = nil) {
        self.content = nil
        self.url = url
        self.urls = nil
        self.onClose = onClose
    }

    init(urls: [URL], onClose: ((Bool) -> Void)? = nil) {
        self.content = nil
        self.url = nil
        self.urls = urls
        self.onClose = onClose
    }

    init(content: PhonePromiseShareContent, onClose: ((Bool) -> Void)? = nil) {
        self.content = content
        self.url = nil
        self.urls = nil
        self.onClose = onClose
    }

    func makeUIViewController(context: Context) -> PhonePromiseShareController {
        let controller: PhonePromiseShareController
        if let content {
            controller = PhonePromiseShareController.make(content)
        } else if let urls {
            controller = PhonePromiseShareController.addresses(urls)
        } else if let url {
            controller = PhonePromiseShareController.address(url)
        } else {
            controller = PhonePromiseShareController(activityItems: [], applicationActivities: nil)
        }
        controller.onClose = onClose
        return controller
    }

    func updateUIViewController(_ controller: PhonePromiseShareController, context: Context) {}
}

// MARK: - Shared Links („Link erstellen…“ & „Zu Link hinzufügen…“, 0 Bytes Download)

/// Baut die teilbare öffentliche URL für einen `SharedLinkInfo` analog zum Mac-Client.
enum PhoneSharedLinkURL {
    static func urlString(for link: SharedLinkInfo, baseURL: URL) -> String {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let slug = link.slug, !slug.isEmpty {
            return "\(base)/s/\(slug)"
        }
        return "\(base)/share/\(link.key)"
    }

    static func url(for link: SharedLinkInfo, baseURL: URL) -> URL? {
        URL(string: urlString(for: link, baseURL: baseURL))
    }
}

/// Auslöser für die Link-Blätter aus den `PhonePromiseLinkActivity`-Aktionen.
struct PhoneSharedLinkAction: Identifiable, Equatable {
    enum Kind: Equatable {
        case create
        case add
    }

    let id = UUID()
    let kind: Kind
    let assetIds: [String]
}

/// Präsentiert entweder „Link erstellen…“ oder „Zu Link hinzufügen…“ als modales Blatt (0 Bytes Download).
struct PhoneSharedLinkSheet: View {
    let action: PhoneSharedLinkAction
    let apiClient: ImmichAPIClient

    @State private var mode: PhoneSharedLinkAction.Kind

    init(action: PhoneSharedLinkAction, apiClient: ImmichAPIClient) {
        self.action = action
        self.apiClient = apiClient
        _mode = State(initialValue: action.kind)
    }

    var body: some View {
        switch mode {
        case .create:
            PhoneLinkErstellenBlatt(assetIds: action.assetIds, apiClient: apiClient)
        case .add:
            PhoneZuLinkHinzufuegenBlatt(
                assetIds: action.assetIds,
                apiClient: apiClient,
                onSwitchToCreate: { mode = .create }
            )
        }
    }
}

/// Formular zum Erstellen eines öffentlichen Immich-Links ohne Download von Originaldateien.
struct PhoneLinkErstellenBlatt: View {
    let assetIds: [String]
    let apiClient: ImmichAPIClient

    @Environment(\.dismiss) private var dismiss
    @State private var descriptionText = ""
    @State private var showMetadata = true
    @State private var allowDownload = true
    @State private var busy = false
    @State private var createdURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if let createdURL {
                    PhoneLinkErgebnisSektion(
                        url: createdURL,
                        headerTitle: Self.createdHeaderTitle,
                        footerText: Self.createdFooterText
                    )
                } else {
                    Section {
                        TextField(Self.descriptionPlaceholder, text: $descriptionText)
                    } header: {
                        Text(verbatim: Self.descriptionHeader)
                    } footer: {
                        Text(verbatim: Self.descriptionFooter)
                    }

                    Section {
                        Toggle(Self.showMetadataLabel, isOn: $showMetadata)
                            .onChange(of: showMetadata) { _, shown in
                                if !shown {
                                    allowDownload = false
                                }
                            }
                        Toggle(Self.allowDownloadLabel, isOn: $allowDownload)
                            .disabled(!showMetadata)
                    } header: {
                        Text(verbatim: Self.permissionsHeader)
                    } footer: {
                        Text(verbatim: Self.zeroBytesNote)
                    }
                }
            }
            .navigationTitle(Self.navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if createdURL != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(Self.doneButton) {
                            dismiss()
                        }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(Self.cancelButton, role: .cancel) {
                            dismiss()
                        }
                        .disabled(busy)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if busy {
                            ProgressView()
                        } else {
                            Button(Self.createButton) {
                                Task { await createLink() }
                            }
                            .disabled(assetIds.isEmpty)
                        }
                    }
                }
            }
            .alert(Self.errorAlertTitle, isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button(Self.okButton, role: .cancel) { errorMessage = nil }
            } message: {
                Text(verbatim: errorMessage ?? "")
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func createLink() async {
        guard !busy, !assetIds.isEmpty else { return }
        busy = true
        defer { busy = false }
        let trimmed = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let link = try await apiClient.createSharedLink(
                assetIds: assetIds,
                description: trimmed.isEmpty ? nil : trimmed,
                showMetadata: showMetadata,
                allowDownload: allowDownload
            )
            if let url = PhoneSharedLinkURL.url(for: link, baseURL: apiClient.baseURL) {
                createdURL = url
            } else {
                errorMessage = Self.invalidURLError
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let navigationTitle = String(localized: "Create Link")
    private static let descriptionHeader = String(localized: "Description")
    private static let descriptionPlaceholder = String(localized: "Optional description")
    private static let descriptionFooter = String(localized: "Helps identify the shared link later.")
    private static let permissionsHeader = String(localized: "Visitors")
    private static let showMetadataLabel = String(localized: "Show Metadata")
    private static let allowDownloadLabel = String(localized: "Allow Download")
    private static let zeroBytesNote = String(localized: "Creates a link on your Immich server without downloading files.")
    private static let createdHeaderTitle = String(localized: "Link Created")
    private static let createdFooterText = String(localized: "Anyone with this link can view the selected items.")
    private static let cancelButton = String(localized: "Cancel")
    private static let createButton = String(localized: "Create")
    private static let doneButton = String(localized: "Done")
    private static let errorAlertTitle = String(localized: "Couldn’t Create Link")
    private static let okButton = String(localized: "OK")
    private static let invalidURLError = String(localized: "The server returned an invalid shared link URL.")
}

/// Liste bestehender Einzel-Links zum Hinzufügen ausgewählter Assets (0 Bytes Download).
struct PhoneZuLinkHinzufuegenBlatt: View {
    let assetIds: [String]
    let apiClient: ImmichAPIClient
    var onSwitchToCreate: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var links: [SharedLinkInfo] = []
    @State private var loading = true
    @State private var addingLinkId: String?
    @State private var addedURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let addedURL {
                    PhoneLinkErgebnisSektion(
                        url: addedURL,
                        headerTitle: Self.addedHeaderTitle,
                        footerText: Self.addedFooterText
                    )
                } else {
                    Section {
                        ForEach(links) { link in
                            linkRow(link)
                        }
                    } footer: {
                        if !links.isEmpty {
                            Text(verbatim: assetIds.count == 1 ? Self.singleFooter : Self.multiFooter)
                        }
                    }
                }
            }
            .overlay {
                if addedURL == nil {
                    if loading && links.isEmpty {
                        ProgressView()
                    } else if !loading && links.isEmpty {
                        ContentUnavailableView {
                            Label(Self.emptyTitle, systemImage: "link")
                        } description: {
                            Text(verbatim: Self.emptyDescription)
                        } actions: {
                            Button(Self.createInsteadButton) {
                                onSwitchToCreate()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .navigationTitle(Self.navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if addedURL != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(Self.doneButton) {
                            dismiss()
                        }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(Self.cancelButton, role: .cancel) {
                            dismiss()
                        }
                        .disabled(addingLinkId != nil)
                    }
                }
            }
            .task {
                await loadLinks()
            }
            .alert(Self.errorAlertTitle, isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button(Self.okButton, role: .cancel) { errorMessage = nil }
            } message: {
                Text(verbatim: errorMessage ?? "")
            }
        }
        .interactiveDismissDisabled(addingLinkId != nil)
    }

    private func linkRow(_ link: SharedLinkInfo) -> some View {
        Button {
            Task { await addAssets(to: link) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "link")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Marke.akzent)
                    .frame(width: 36, height: 36)
                    .background(Marke.akzent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: displayTitle(for: link))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: itemCountText(for: link))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if addingLinkId == link.id {
                    ProgressView()
                } else if link.password != nil {
                    Image(systemName: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(addingLinkId != nil || assetIds.isEmpty)
    }

    private func displayTitle(for link: SharedLinkInfo) -> String {
        if let desc = link.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return desc
        }
        if let slug = link.slug?.trimmingCharacters(in: .whitespacesAndNewlines), !slug.isEmpty {
            return slug
        }
        return link.key
    }

    private func itemCountText(for link: SharedLinkInfo) -> String {
        let count = link.assets.count
        return String(localized: "\(count) items")
    }

    private func loadLinks() async {
        loading = true
        defer { loading = false }
        do {
            let allLinks = try await apiClient.getSharedLinks()
            let individual = allLinks.filter { $0.type.uppercased() == "INDIVIDUAL" }
            links = individual.isEmpty ? allLinks.filter { $0.album == nil } : individual
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func addAssets(to link: SharedLinkInfo) async {
        guard addingLinkId == nil, !assetIds.isEmpty else { return }
        addingLinkId = link.id
        defer { addingLinkId = nil }
        do {
            try await apiClient.addAssetsToSharedLink(linkId: link.id, assetIds: assetIds)
            if let url = PhoneSharedLinkURL.url(for: link, baseURL: apiClient.baseURL) {
                addedURL = url
            } else {
                errorMessage = Self.invalidURLError
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let navigationTitle = String(localized: "Add to Link")
    private static let addedHeaderTitle = String(localized: "Added to Link")
    private static let addedFooterText = String(localized: "Anyone with this link can view the added items.")
    private static let singleFooter = String(localized: "The selected item will be added to the chosen link.")
    private static let multiFooter = String(localized: "The selected items will be added to the chosen link.")
    private static let emptyTitle = String(localized: "No Links")
    private static let emptyDescription = String(localized: "Create a link first to add items to it.")
    private static let createInsteadButton = String(localized: "Create Link…")
    private static let cancelButton = String(localized: "Cancel")
    private static let doneButton = String(localized: "Done")
    private static let errorAlertTitle = String(localized: "Couldn’t Add to Link")
    private static let okButton = String(localized: "OK")
    private static let invalidURLError = String(localized: "The server returned an invalid shared link URL.")
}

/// Anzeige der fertigen Link-URL inkl. Kopier- und Teilen-Schaltfläche.
private struct PhoneLinkErgebnisSektion: View {
    let url: URL
    let headerTitle: String
    let footerText: String

    @State private var copied = false
    @State private var shareURL: PhoneLinkTeilenZiel?

    var body: some View {
        Section {
            Text(verbatim: url.absoluteString)
                .font(.callout.monospaced())
                .textSelection(.enabled)

            Button {
                UIPasteboard.general.string = url.absoluteString
                copied.toggle()
            } label: {
                Label(Self.copyLabel, systemImage: "doc.on.doc")
            }

            Button {
                shareURL = PhoneLinkTeilenZiel(url: url)
            } label: {
                Label(Self.shareLabel, systemImage: "square.and.arrow.up")
            }
        } header: {
            Text(verbatim: headerTitle)
        } footer: {
            Text(verbatim: footerText)
        }
        .sensoryFeedback(.success, trigger: copied)
        .sheet(item: $shareURL) { target in
            PhoneTeilenBlatt(url: target.url)
        }
    }

    private static let copyLabel = String(localized: "Copy Link")
    private static let shareLabel = String(localized: "Share Link")
}

private struct PhoneLinkTeilenZiel: Identifiable {
    let id = UUID()
    let url: URL
}
