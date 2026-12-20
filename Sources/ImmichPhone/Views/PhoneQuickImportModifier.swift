import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Empfängt eine aus `PhotosPicker` exportierte Datei in einem eigenen Temp-Ordner,
/// bevor das System die kurzlebige Sandbox-URL des Pickers wieder löscht.
struct PhonePickerTransferDatei: Transferable, Sendable {
    let url: URL
    let dateiname: String
    let tempOrdner: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let originalName = received.file.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeName = originalName.isEmpty ? "upload-\(UUID().uuidString).dat" : originalName
            let ordner = FileManager.default.temporaryDirectory
                .appending(path: "pocket-pick-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: ordner, withIntermediateDirectories: true)
            let zielURL = ordner.appending(path: safeName)
            try FileManager.default.copyItem(at: received.file, to: zielURL)
            return PhonePickerTransferDatei(url: zielURL, dateiname: safeName, tempOrdner: ordner)
        }
    }

    func alsQuelle() -> PhonePickerDateiQuelle {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path())
        let created = attrs?[.creationDate] as? Date ?? Date()
        let modified = attrs?[.modificationDate] as? Date ?? created
        let ordner = tempOrdner
        return PhonePickerDateiQuelle(
            id: UUID().uuidString,
            dateiURL: url,
            dateiname: dateiname,
            erstellungsDatum: created,
            aenderungsDatum: modified,
            cleanup: {
                try? FileManager.default.removeItem(at: ordner)
            }
        )
    }
}

/// Bindet den systemeigenen `PhotosPicker` (Stufe 1, ohne Vollzugriff) an eine Ansicht.
///
/// Wenn bereits Lesezugriff auf Apple Fotos erteilt ist und die gewählten `itemIdentifier`
/// sich als `PHAsset` auflösen lassen, nutzt der Import automatisch den byte-identischen
/// `PHAssetResourceManager`-Pfad (inkl. Live-Photo-Video).
struct PhoneQuickImportModifier: ViewModifier {
    @Binding var isPresented: Bool
    let apiClient: ImmichAPIClient
    let targetAlbumId: String?
    let onAbgeschlossen: @MainActor (PhoneImportZusammenfassung) -> Void

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var wartendeItems: [PhotosPickerItem] = []
    @State private var zeigtMobilfunkWarnung = false

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPresented,
                selection: $pickerItems,
                maxSelectionCount: 100,
                matching: .any(of: [.images, .videos]),
                preferredItemEncoding: .current,
                photoLibrary: .shared()
            )
            .onChange(of: pickerItems) { _, neueItems in
                guard !neueItems.isEmpty else { return }
                pickerItems = []
                if PhoneImportNetzRegel.darfLaden(
                    nurWLAN: PhoneImportEinstellungen.nurWLAN(),
                    istTeuer: PhoneNetzMonitor.shared.istTeuer,
                    erzwingeMobilfunk: false
                ) {
                    starteUpload(items: neueItems)
                } else {
                    wartendeItems = neueItems
                    zeigtMobilfunkWarnung = true
                }
            }
            .alert(String(localized: "On Cellular Connection"), isPresented: $zeigtMobilfunkWarnung) {
                Button(String(localized: "Upload Anyway")) {
                    let items = wartendeItems
                    wartendeItems = []
                    starteUpload(items: items)
                }
                Button(String(localized: "Cancel"), role: .cancel) {
                    wartendeItems = []
                }
            } message: {
                Text(String(localized: "Wi-Fi only is enabled for Apple Photos imports. Upload the selected items over cellular anyway?"))
            }
    }

    private func starteUpload(items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let client = apiClient
        let albumId = targetAlbumId
        let fortschritt = PhoneImportFortschritt.shared
        let callback = onAbgeschlossen

        let uploadTask = Task.detached(priority: .userInitiated) {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            let darfPhotoKit = (status == .authorized || status == .limited)

            var photoKitKandidaten: [PhoneImportKandidat] = []
            var fallbackItems: [PhotosPickerItem] = []

            if darfPhotoKit {
                let ids = items.compactMap(\.itemIdentifier)
                let aufgeloest = await PhonePhotoKitQuelle.ladeEinzelKandidaten(identifiers: ids)
                for item in items {
                    if let id = item.itemIdentifier, let kandidat = aufgeloest[id] {
                        photoKitKandidaten.append(kandidat)
                    } else {
                        fallbackItems.append(item)
                    }
                }
            } else {
                fallbackItems = items
            }

            var transferDateien: [PhonePickerDateiQuelle] = []
            for item in fallbackItems {
                if Task.isCancelled { break }
                if let geladen = try? await item.loadTransferable(type: PhonePickerTransferDatei.self) {
                    transferDateien.append(geladen.alsQuelle())
                }
            }

            let dienst = PhoneAppleImportDienst(apiClient: client)
            let ergebnis: PhoneImportZusammenfassung
            if !photoKitKandidaten.isEmpty && transferDateien.isEmpty {
                ergebnis = await dienst.ladeKandidatenHoch(
                    photoKitKandidaten,
                    targetAlbumId: albumId,
                    fortschritt: fortschritt
                )
            } else if photoKitKandidaten.isEmpty {
                ergebnis = await dienst.ladePickerDateienHoch(
                    transferDateien,
                    targetAlbumId: albumId,
                    fortschritt: fortschritt
                )
            } else {
                let teil1 = await dienst.ladeKandidatenHoch(
                    photoKitKandidaten,
                    targetAlbumId: albumId,
                    fortschritt: nil
                )
                let teil2 = await dienst.ladePickerDateienHoch(
                    transferDateien,
                    targetAlbumId: albumId,
                    fortschritt: nil
                )
                ergebnis = PhoneImportZusammenfassung(
                    hochgeladen: teil1.hochgeladen + teil2.hochgeladen,
                    duplikate: teil1.duplikate + teil2.duplikate,
                    insAlbumHinzugefuegt: teil1.insAlbumHinzugefuegt + teil2.insAlbumHinzugefuegt,
                    fehlgeschlagen: teil1.fehlgeschlagen + teil2.fehlgeschlagen,
                    abgebrochen: teil1.abgebrochen || teil2.abgebrochen,
                    fehlerMeldungen: teil1.fehlerMeldungen + teil2.fehlerMeldungen
                )
                await MainActor.run {
                    fortschritt.beende(zusammenfassung: ergebnis)
                }
            }

            await MainActor.run {
                callback(ergebnis)
            }
        }

        fortschritt.starte(gesamt: items.count, task: uploadTask)
    }
}

extension View {
    /// Hängt den schnellen Apple-Fotos-Picker (Stufe 1) an diese Ansicht.
    func phoneQuickImport(
        isPresented: Binding<Bool>,
        apiClient: ImmichAPIClient,
        targetAlbumId: String?,
        onAbgeschlossen: @escaping @MainActor (PhoneImportZusammenfassung) -> Void = { _ in }
    ) -> some View {
        modifier(
            PhoneQuickImportModifier(
                isPresented: isPresented,
                apiClient: apiClient,
                targetAlbumId: targetAlbumId,
                onAbgeschlossen: onAbgeschlossen
            )
        )
    }
}
