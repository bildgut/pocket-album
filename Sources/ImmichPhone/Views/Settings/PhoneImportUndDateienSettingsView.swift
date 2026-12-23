import SwiftUI

/// Unterseite „Import & Dateien“: Apple-Fotos-Import sowie Dateien-App & iMessage-Integration.
struct PhoneImportUndDateienSettingsView: View {
    @Environment(ConnectionManager.self) private var connection

    @AppStorage(PhoneImportEinstellungen.nurWLANKey, store: AppEnvironment.defaults)
    private var importNurWLAN = true

    @State private var wartendeUploads = 0
    @State private var zeigtDateienDeaktivierenWarnung = false
    @State private var ausstehendeUploadsWarnungAnzahl = 0

    private var driveService: PhoneDriveService { PhoneDriveService.shared }

    var body: some View {
        let gate = ScopeActionGate(rechte: connection.keyRechte)

        List {
            if gate.canUploadAssets {
                Section {
                    Toggle(
                        String(localized: "Upload on Wi-Fi only"),
                        isOn: $importNurWLAN
                    )
                } header: {
                    Text(String(localized: "Apple Photos Import"))
                } footer: {
                    Text(String(localized: "Warns before uploading selected Apple Photos over cellular connections."))
                        .font(.caption)
                }
            }

            Section {
                Toggle(
                    String(localized: "Show in Files App"),
                    isOn: Binding(
                        get: { driveService.isEnabled },
                        set: { newValue in
                            if newValue {
                                Task {
                                    await driveService.enable(connection: connection)
                                    await aktualisiereDateienStatus()
                                }
                            } else {
                                Task {
                                    let pending = await driveService.filesWaitingInUpload()
                                    if pending > 0 {
                                        ausstehendeUploadsWarnungAnzahl = pending
                                        zeigtDateienDeaktivierenWarnung = true
                                    } else {
                                        await driveService.disable()
                                        await aktualisiereDateienStatus()
                                    }
                                }
                            }
                        }
                    )
                )
                .disabled(driveService.isBusy)

                Toggle(
                    String(localized: "Upload folder in Files"),
                    isOn: Binding(
                        get: { gate.canUploadAssets && driveService.uploadEnabled },
                        set: { newValue in
                            Task {
                                await driveService.setUploadEnabled(newValue, connection: connection)
                                await aktualisiereDateienStatus()
                            }
                        }
                    )
                )
                .disabled(driveService.isBusy || !driveService.isEnabled || !gate.canUploadAssets)

                Toggle(
                    String(localized: "Create albums for uploaded folders"),
                    isOn: Binding(
                        get: { gate.canCreateUploadAlbum && driveService.uploadFoldersAsAlbums },
                        set: { newValue in
                            Task {
                                await driveService.setUploadFoldersAsAlbums(newValue, connection: connection)
                            }
                        }
                    )
                )
                .disabled(driveService.isBusy || !driveService.isEnabled || !driveService.uploadEnabled || !gate.canCreateUploadAlbum)

                LabeledContent("Pending Uploads") {
                    Text(verbatim: "\(wartendeUploads)")
                        .monospacedDigit()
                        .foregroundStyle(wartendeUploads > 0 ? Color.orange : Color.secondary)
                }

                Button {
                    Task { await driveService.showInFiles() }
                } label: {
                    Label("Open in Files", systemImage: "folder")
                }
                .disabled(driveService.isBusy || !driveService.isEnabled)

                if driveService.isEnabled && driveService.needsFilesEnable {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                        Text("Still disabled in the Files app: Open Files → Browse → Edit and enable Pocket Album.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let error = driveService.lastError, !error.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(verbatim: error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Files App & iMessage")
            } footer: {
                if !gate.canUploadAssets {
                    Text("Integrates your Immich library into the iOS Files app and shares your sign-in with the iMessage extension. Uploads require an API key with upload permission.")
                        .font(.caption)
                } else {
                    Text("Integrates your Immich library and upload folder into the iOS Files app and shares your sign-in with the iMessage extension.")
                        .font(.caption)
                }
            }
        }
        .navigationTitle("Import & Files")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await aktualisiereDateienStatus()
        }
        .alert(
            String(localized: "Remove pending uploads?"),
            isPresented: $zeigtDateienDeaktivierenWarnung
        ) {
            Button(String(localized: "Disable"), role: .destructive) {
                Task {
                    await driveService.disable()
                    await aktualisiereDateienStatus()
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "\(ausstehendeUploadsWarnungAnzahl) file(s) in the Files app are still waiting to upload. Disabling will remove them from the Files location."))
        }
    }

    private func aktualisiereDateienStatus() async {
        await driveService.refreshDomainStatus()
        wartendeUploads = await driveService.filesWaitingInUpload()
    }
}
