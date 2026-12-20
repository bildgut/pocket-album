import SwiftUI
import SwiftData

/// Blatt „Offline speichern“: Qualität für Fotos und Videos, Mobilfunk, Größe vorab.
struct PhoneOfflineBlatt: View {
    @State var modell: PhoneOfflineBlattModell
    let apiClient: ImmichAPIClient
    var entfernen: (() -> Void)? = nil
    let speichern: (OfflineWahl) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var zeigtEntfernenFrage = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: modell.titel)
                        .font(.headline)
                    zaehlung
                }
                Section {
                    Picker(Self.fotosTitel, selection: $modell.wahl.fotos) {
                        Text(Self.vorschauText).tag(OfflineWahl.Fotos.vorschau)
                        Text(Self.originalText).tag(OfflineWahl.Fotos.original)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(Self.fotosTitel)
                } footer: {
                    Text(Self.hinweis(fuer: modell.wahl.fotos))
                }
                Section {
                    Picker(Self.videosTitel, selection: $modell.wahl.videos) {
                        Text(Self.keineText).tag(OfflineWahl.Videos.keine)
                        Text(Self.kleinText).tag(OfflineWahl.Videos.klein)
                        Text(Self.originalText).tag(OfflineWahl.Videos.original)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(Self.videosTitel)
                } footer: {
                    Text(Self.hinweis(fuer: modell.wahl.videos))
                }
                Section {
                    Toggle(Self.mobilfunkText, isOn: $modell.wahl.mobilfunk)
                }
                Section {
                    LabeledContent(Self.groesseText) {
                        if let bytes = modell.schaetzung {
                            Text(String(localized: "≈ \(bytes.formatted(.byteCount(style: .file)))",
                                        comment: "Estimated size, e.g. „≈ 1.2 GB“"))
                        } else if modell.laden == .laedt {
                            ProgressView()
                        } else {
                            Text(Self.unbekanntText).foregroundStyle(.secondary)
                        }
                    }
                    if let frei = modell.freierPlatz {
                        LabeledContent(Self.freiText, value: frei.formatted(.byteCount(style: .file)))
                    }
                } footer: {
                    if !modell.passt {
                        Text(Self.zuWenigPlatzText).foregroundStyle(.red)
                    }
                }
                if entfernen != nil {
                    Section {
                        Button(Self.entfernenKnopfText, role: .destructive) {
                            zeigtEntfernenFrage = true
                        }
                    }
                }
            }
            .navigationTitle(Self.speichernText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Self.abbrechenText) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(Self.sichernKurzText) {
                        speichern(modell.wahl)
                        dismiss()
                    }
                    .disabled(!modell.passt)
                }
            }
            .task { await modell.lade(apiClient: apiClient) }
            .alert(
                String(localized: "Remove “\(modell.titel)” from this iPhone?"),
                isPresented: $zeigtEntfernenFrage
            ) {
                Button(Self.abbrechenText, role: .cancel) {}
                Button(Self.entfernenBestaetigenText, role: .destructive) {
                    entfernen?()
                    dismiss()
                }
            } message: {
                Text(Self.entfernenHinweisText)
            }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private var zaehlung: some View {
        switch modell.laden {
        case .fertig:
            // Zwei Schlüssel mit Pluralformen statt einem gemeinsamen — sonst
            // stünde „1 Fotos · 1 Videos“ da.
            Text(Self.zaehlText(fotos: modell.anzahlFotos, videos: modell.anzahlVideos))
        case .laedt:
            HStack {
                Text(Self.zaehltText)
                Spacer()
                ProgressView()
            }
        case .fehlgeschlagen:
            if let anzahl = modell.bekannteAnzahl {
                Text(String(localized: "\(anzahl) items"))
            } else {
                Text(Self.unbekanntText).foregroundStyle(.secondary)
            }
        }
    }

    /// „12 photos · 3 videos“ — ein Teil mit Anzahl 0 fällt weg, damit kein
    /// „· 0 videos“ dasteht. Sind beide 0, bleibt „0 items“.
    static func zaehlText(fotos: Int, videos: Int) -> String {
        var teile: [String] = []
        if fotos > 0 { teile.append(String(localized: "\(fotos) photos")) }
        if videos > 0 { teile.append(String(localized: "\(videos) videos")) }
        return teile.isEmpty ? String(localized: "\(0) items") : teile.joined(separator: " · ")
    }

    private static let fotosTitel = String(localized: "Photos")
    private static let videosTitel = String(localized: "Videos")
    private static let vorschauText = String(localized: "Preview")
    private static let originalText = String(localized: "Original")
    private static let keineText = String(localized: "None")
    private static let kleinText = String(localized: "Small")
    /// Erklärtext zur **gewählten** Option — vorher stand hier immer der
    /// Vorschau- bzw. Klein-Text, auch wenn „Original“ oder „Keine“ gewählt war.
    static func hinweis(fuer fotos: OfflineWahl.Fotos) -> String {
        switch fotos {
        case .vorschau: String(localized: "Previews look sharp on screen and need about a tenth of the space.")
        case .original: String(localized: "Originals keep every detail and all metadata, and need the most space.")
        }
    }

    static func hinweis(fuer videos: OfflineWahl.Videos) -> String {
        switch videos {
        case .keine: String(localized: "Videos stay in the cloud and play only when you're online.")
        case .klein: String(localized: "Small videos are converted by the server and play everywhere.")
        case .original: String(localized: "Original videos keep full quality but can take up a lot of space.")
        }
    }
    private static let mobilfunkText = String(localized: "Also over Cellular")
    private static let groesseText = String(localized: "Estimated Size")
    private static let freiText = String(localized: "Free on This iPhone")
    private static let unbekanntText = String(localized: "Unknown")
    private static let zuWenigPlatzText = String(localized: "Not enough free space for this choice.")
    private static let zaehltText = String(localized: "Counting…")
    private static let abbrechenText = String(localized: "Cancel")
    private static let speichernText = String(localized: "Keep Offline")
    private static let sichernKurzText = String(localized: "Save")
    private static let entfernenKnopfText = String(localized: "Remove from This iPhone")
    private static let entfernenBestaetigenText = String(localized: "Remove")
    private static let entfernenHinweisText = String(localized: "The photos stay on the server.")
}

/// Hängt das Blatt an eine Ansicht — dieselbe Verdrahtung im Albumraster
/// (Kontextmenü) und im Albumdetail (Knopf im Kopf). Vorgabe ist bei bereits
/// gespeicherten Alben deren bisherige Wahl (inkl. Entfernen-Option), sonst die
/// zuletzt getroffene Wahl.
private struct PhoneOfflineBlattAnbindung: ViewModifier {
    @Binding var album: Album?
    let offline: PhoneOfflineModel

    @Environment(ConnectionManager.self) private var connection
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content.sheet(item: $album) { album in
            if let apiClient = connection.apiClient {
                let pinId = OfflinePin.pinId(kind: .album, targetId: album.id)
                let speicher = OfflineWahlSpeicher()
                let istOfflineGespeichert = offline.badge(for: album.id) != .cloud
                let startWahl = speicher.wahl(fuer: pinId)
                    ?? (istOfflineGespeichert
                        ? OfflineWahl(fotos: .original, videos: .original, mobilfunk: false)
                        : speicher.letzte)
                PhoneOfflineBlatt(
                    modell: PhoneOfflineBlattModell(
                        album: album,
                        wahl: startWahl,
                        freierPlatz: PhoneOfflineBlattModell.freierPlatz()
                    ),
                    apiClient: apiClient,
                    entfernen: istOfflineGespeichert ? {
                        offline.gibFrei(album: album, context: modelContext, apiClient: apiClient)
                    } : nil
                ) { wahl in
                    offline.nimmOffline(album: album, wahl: wahl, context: modelContext, apiClient: apiClient)
                }
            }
        }
    }
}

extension View {
    func offlineBlatt(album: Binding<Album?>, offline: PhoneOfflineModel) -> some View {
        modifier(PhoneOfflineBlattAnbindung(album: album, offline: offline))
    }
}
