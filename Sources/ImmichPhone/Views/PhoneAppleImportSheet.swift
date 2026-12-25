import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Reise-Import-Blatt („Neu auf diesem iPhone“):
/// Prüft lokale Apple-Fotos per SHA-1 gegen den Server und lädt ausgewählte Originale
/// inkl. Live-Photo-Video byte-identisch hoch.
struct PhoneAppleImportSheet: View {
    let apiClient: ImmichAPIClient
    let festesZielAlbum: Album?
    let verfuegbareAlben: [Album]
    let kannInAlbumLegen: Bool
    let onWechselZuManuell: () -> Void
    let onImportiert: @MainActor (PhoneImportZusammenfassung) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var modell: PhoneAppleImportModell
    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var zeigtMobilfunkWarnung = false
    @State private var ergebnisHinweis: PhoneImportZusammenfassung?

    private var fortschritt: PhoneImportFortschritt { .shared }

    init(
        apiClient: ImmichAPIClient,
        festesZielAlbum: Album? = nil,
        verfuegbareAlben: [Album] = [],
        kannInAlbumLegen: Bool = true,
        onWechselZuManuell: @escaping () -> Void = {},
        onImportiert: @escaping @MainActor (PhoneImportZusammenfassung) -> Void = { _ in }
    ) {
        self.apiClient = apiClient
        self.festesZielAlbum = festesZielAlbum
        self.verfuegbareAlben = verfuegbareAlben
        self.kannInAlbumLegen = kannInAlbumLegen
        self.onWechselZuManuell = onWechselZuManuell
        self.onImportiert = onImportiert
        self._modell = State(initialValue: PhoneAppleImportModell(festesZielAlbumId: festesZielAlbum?.id))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch authStatus {
                case .authorized, .limited:
                    hauptInhalt
                case .notDetermined:
                    berechtigungAnfragenView
                case .denied, .restricted:
                    zugriffVerweigertView
                @unknown default:
                    zugriffVerweigertView
                }
            }
            .navigationTitle(String(localized: "Apple Photos Import"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) {
                        modell.scanAbbrechen()
                        dismiss()
                    }
                }
            }
        }
        .task {
            authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if authStatus == .authorized || authStatus == .limited {
                await modell.ladeUndPruefe(apiClient: apiClient)
            }
        }
        .alert(String(localized: "On Cellular Connection"), isPresented: $zeigtMobilfunkWarnung) {
            Button(String(localized: "Upload Anyway")) {
                starteUpload(erzwingeMobilfunk: true)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Wi-Fi only is enabled. Upload the selected items over cellular anyway?"))
        }
    }

    // MARK: - Berechtigungszustände

    private var berechtigungAnfragenView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "photo.badge.plus")
                .font(.system(size: 48))
                .foregroundStyle(Marke.akzent)

            Text(String(localized: "Find New Photos on This iPhone"))
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)

            Text(String(localized: "Pocket Album reads your photos to check which ones are already on your server and uploads byte-exact originals. Nothing in Apple Photos is changed or deleted."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            VStack(spacing: 12) {
                Button {
                    Task {
                        let neu = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                        authStatus = neu
                        if neu == .authorized || neu == .limited {
                            await modell.ladeUndPruefe(apiClient: apiClient)
                        }
                    }
                } label: {
                    Text(String(localized: "Allow Photo Access"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Marke.akzent)

                Button {
                    dismiss()
                    onWechselZuManuell()
                } label: {
                    Text(String(localized: "Pick Photos Manually"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 32)
            Spacer()
        }
        .padding()
    }

    private var zugriffVerweigertView: some View {
        ContentUnavailableView {
            Label(String(localized: "No Access to Apple Photos"), systemImage: "photo.on.rectangle.angled")
        } description: {
            Text(String(localized: "Allow photo access in Settings, or pick individual photos manually without full access."))
        } actions: {
            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                Button(String(localized: "Open Settings")) {
                    openURL(settingsURL)
                }
                .buttonStyle(.borderedProminent)
                .tint(Marke.akzent)
            }
            Button(String(localized: "Pick Photos Manually")) {
                dismiss()
                onWechselZuManuell()
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Hauptansicht

    private var hauptInhalt: some View {
        VStack(spacing: 0) {
            if authStatus == .limited {
                eingeschraenkterZugriffLeiste
            }

            if let ergebnisHinweis {
                zusammenfassungLeiste(ergebnisHinweis)
            }

            kopfLeiste

            Divider()

            kandidatenInhalt
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            fussLeiste
        }
    }

    private var eingeschraenkterZugriffLeiste: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.rectangle.stack")
                .foregroundStyle(.secondary)
            Text(String(localized: "Limited Photo Access"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Manage Selection")) {
                oeffneLimitedLibraryPicker()
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
            .tint(Marke.akzent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func zusammenfassungLeiste(_ summary: PhoneImportZusammenfassung) -> some View {
        HStack(spacing: 8) {
            Image(systemName: summary.fehlgeschlagen > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(summary.fehlgeschlagen > 0 ? Color.orange : Color.green)
            Text(summary.kurzText)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                ergebnisHinweis = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel(String(localized: "Dismiss"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.thinMaterial)
    }

    private var kopfLeiste: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Menu {
                    Section(String(localized: "Time Range")) {
                        ForEach(PhoneImportZeitraum.allCases) { zeitraum in
                            Button {
                                Task { await modell.waehleQuelle(.zeitraum(zeitraum), apiClient: apiClient) }
                            } label: {
                                if case .zeitraum(zeitraum) = modell.quelle {
                                    Label(zeitraum.titel, systemImage: "checkmark")
                                } else {
                                    Text(zeitraum.titel)
                                }
                            }
                        }
                    }

                    if !modell.alben.isEmpty {
                        Section(String(localized: "Apple Photos Albums")) {
                            ForEach(modell.alben) { album in
                                Button {
                                    Task { await modell.waehleQuelle(.appleAlbum(album), apiClient: apiClient) }
                                } label: {
                                    let labelText = "\(album.titel) (\(album.anzahl))"
                                    if case .appleAlbum(let aktuell) = modell.quelle, aktuell.id == album.id {
                                        Label(labelText, systemImage: "checkmark")
                                    } else {
                                        Text(labelText)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "calendar")
                        Text(modell.quelle.anzeigeTitel)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.thinMaterial, in: Capsule())
                }
                .tint(.primary)

                Spacer()

                Button {
                    modell.zeigeBereitsGesicherte.toggle()
                } label: {
                    Label(
                        String(localized: "Uploaded"),
                        systemImage: modell.zeigeBereitsGesicherte ? "eye" : "eye.slash"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .tint(modell.zeigeBereitsGesicherte ? Marke.akzent : .secondary)

                if !modell.sichtbareKandidaten.isEmpty {
                    Button {
                        if modell.anzahlAusgewaehlt > 0 {
                            modell.hebeAuswahlAuf()
                        } else {
                            modell.waehleAlleNeuen()
                        }
                    } label: {
                        Text(modell.anzahlAusgewaehlt > 0 ? String(localized: "None") : String(localized: "All New"))
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .tint(Marke.akzent)
                }
            }

            statusLeiste
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private var statusLeiste: some View {
        switch modell.scanPhase {
        case .bereit, .laedtListe:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "Loading Apple Photos…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .prueft(let geprueft, let gesamt):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "Checking \(geprueft) of \(gesamt) against server…"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .fertig:
            Text(scanZusammenfassungText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        case .fehler(let meldung):
            Text(meldung)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private var scanZusammenfassungText: String {
        var teile: [String] = []
        teile.append(String(localized: "\(modell.anzahlNeu) new"))
        if modell.anzahlICloud > 0 {
            teile.append(String(localized: "\(modell.anzahlICloud) in iCloud"))
        }
        if modell.anzahlBereitsAufServer > 0 {
            teile.append(String(localized: "\(modell.anzahlBereitsAufServer) already on server"))
        }
        return teile.joined(separator: " · ")
    }

    @ViewBuilder
    private var kandidatenInhalt: some View {
        let sichtbar = modell.sichtbareKandidaten
        if modell.scanPhase == .laedtListe && modell.kandidaten.isEmpty {
            ProgressView()
                .controlSize(.large)
        } else if sichtbar.isEmpty {
            if !modell.istScannenAktiv && modell.anzahlBereitsAufServer > 0 && !modell.zeigeBereitsGesicherte {
                ContentUnavailableView {
                    Label(String(localized: "Everything Backed Up"), systemImage: "checkmark.icloud")
                } description: {
                    Text(String(localized: "All \(modell.anzahlBereitsAufServer) items in this selection are already on your server."))
                } actions: {
                    Button(String(localized: "Show Already Uploaded")) {
                        modell.zeigeBereitsGesicherte = true
                    }
                    .buttonStyle(.bordered)
                }
            } else if !modell.istScannenAktiv {
                ContentUnavailableView(
                    String(localized: "No Photos Found"),
                    systemImage: "photo.on.rectangle",
                    description: Text(String(localized: "Choose a longer time range or another album."))
                )
            }
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(sichtbar) { kandidat in
                        PhoneAppleThumbnailTile(
                            kandidat: kandidat,
                            ausgewaehlt: modell.ausgewaehlt.contains(kandidat.id)
                        )
                        .onTapGesture {
                            modell.toggleAuswahl(kandidat.id)
                        }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.top, 2)
                .padding(.bottom, 12)
            }
        }
    }

    private var fussLeiste: some View {
        VStack(spacing: 10) {
            if let festesZielAlbum {
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.stack")
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Target Album"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(PhoneAlbumSections.anzeigename(fuer: festesZielAlbum))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
            } else if kannInAlbumLegen && !verfuegbareAlben.isEmpty {
                HStack {
                    Text(String(localized: "Target Album"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker(String(localized: "Target Album"), selection: $modell.zielAlbumId) {
                        Text(String(localized: "Library Only")).tag(String?.none)
                        ForEach(verfuegbareAlben) { album in
                            Text(PhoneAlbumSections.anzeigename(fuer: album)).tag(Optional(album.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(Marke.akzent)
                }
            }

            Toggle(String(localized: "Upload on Wi-Fi only"), isOn: $modell.nurWLAN)
                .font(.subheadline)
                .tint(Marke.akzent)

            if fortschritt.istAktiv {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        ProgressView(value: fortschritt.fortschritt)
                            .progressViewStyle(.linear)
                            .tint(Marke.akzent)
                        Button(String(localized: "Cancel")) {
                            fortschritt.abbrechen()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                        .disabled(fortschritt.brichtAb)
                    }
                    Text(fortschritt.statusText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Button {
                    starteUpload(erzwingeMobilfunk: false)
                } label: {
                    Text(uploadButtonTitel)
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(Marke.akzent)
                .disabled(modell.anzahlAusgewaehlt == 0 || modell.istScannenAktiv)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var uploadButtonTitel: String {
        let anzahl = modell.anzahlAusgewaehlt
        if anzahl == 0 {
            return String(localized: "Select Photos to Upload")
        }
        return String(localized: "Upload \(anzahl) Items")
    }

    private func starteUpload(erzwingeMobilfunk: Bool) {
        let gestartet = modell.starteUpload(
            apiClient: apiClient,
            fortschritt: fortschritt,
            erzwingeMobilfunk: erzwingeMobilfunk
        ) { summary in
            ergebnisHinweis = summary
            onImportiert(summary)
            Task {
                await modell.ladeUndPruefe(apiClient: apiClient)
            }
        }
        if !gestartet {
            zeigtMobilfunkWarnung = true
        }
    }

    private func oeffneLimitedLibraryPicker() {
        let rootVC = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
        guard let rootVC else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: rootVC) { _ in
            Task { @MainActor in
                await modell.ladeUndPruefe(apiClient: apiClient)
            }
        }
    }
}

// MARK: - Thumbnail-Kachel

private struct PhoneAppleThumbnailTile: View {
    let kandidat: PhoneImportKandidat
    let ausgewaehlt: Bool

    @State private var bild: UIImage?
    @State private var requestId: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ZStack {
                    if let bild {
                        Image(uiImage: bild)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(.secondary.opacity(0.16))
                    }

                    if ausgewaehlt {
                        Color.black.opacity(0.18)
                    }
                }
            }
            .clipped()
            .overlay(alignment: .topTrailing) {
                if ausgewaehlt {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white, Marke.akzent)
                        .padding(6)
                } else {
                    Circle()
                        .stroke(.white.opacity(0.9), lineWidth: 1.5)
                        .background(Circle().fill(.black.opacity(0.2)))
                        .frame(width: 20, height: 20)
                        .padding(6)
                }
            }
            .overlay(alignment: .topLeading) {
                if kandidat.istLivePhoto {
                    Image(systemName: "livephoto")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                statusAbzeichen
                    .padding(6)
            }
            .overlay(alignment: .bottomTrailing) {
                if let dauer = kandidat.dauerKurz {
                    Text(dauer)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityTitle)
            .accessibilityAddTraits(ausgewaehlt ? [.isButton, .isSelected] : [.isButton])
            .onAppear {
                ladeThumbnail()
            }
            .onDisappear {
                if requestId != PHInvalidImageRequestID {
                    PHImageManager.default().cancelImageRequest(requestId)
                    requestId = PHInvalidImageRequestID
                }
            }
    }

    private var accessibilityTitle: String {
        var parts = [kandidat.dateiname]
        if let dauer = kandidat.dauerKurz {
            parts.append(dauer)
        }
        if kandidat.istLivePhoto {
            parts.append("Live Photo")
        }
        switch kandidat.status {
        case .bereitsAufServer: parts.append(String(localized: "Already on Server"))
        case .nurInICloud: parts.append(String(localized: "In iCloud"))
        case .fehler: parts.append(String(localized: "Error"))
        case .wirdGeprueft, .neu: break
        }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var statusAbzeichen: some View {
        switch kandidat.status {
        case .bereitsAufServer:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.white, .green)
                .shadow(radius: 2)
        case .nurInICloud:
            Image(systemName: "icloud.and.arrow.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(radius: 2)
        case .fehler:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.white, .orange)
                .shadow(radius: 2)
        case .wirdGeprueft, .neu:
            EmptyView()
        }
    }

    private func ladeThumbnail() {
        guard bild == nil, requestId == PHInvalidImageRequestID else { return }
        let localId = kandidat.id
        let scale = UITraitCollection.current.displayScale
        let targetSide = min(480, max(240, 140 * scale))
        let target = CGSize(width: targetSide, height: targetSide)
        Task { @MainActor in
            let asset = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject
            }.value
            guard let asset, bild == nil, requestId == PHInvalidImageRequestID else { return }
            let optionen = PHImageRequestOptions()
            optionen.deliveryMode = .opportunistic
            optionen.resizeMode = .fast
            optionen.isNetworkAccessAllowed = true
            requestId = PHImageManager.default().requestImage(
                for: asset,
                targetSize: target,
                contentMode: .aspectFill,
                options: optionen
            ) { image, _ in
                if let image {
                    Task { @MainActor in
                        bild = image
                    }
                }
            }
        }
    }
}
