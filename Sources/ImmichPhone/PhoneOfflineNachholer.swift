import SwiftUI
import SwiftData
import UIKit

/// Stößt am Telefon Offline-Läufe an, die am Mac die SyncEngine anstößt: beim
/// Start (sobald ein Client steht) und bei jeder Rückkehr in den Vordergrund.
/// Ohne das lüde ein Album, das beim App-Ende mitten im Download war oder auf
/// WLAN wartete, erst beim nächsten Tipp auf „Jetzt laden“ weiter. Den Wechsel
/// auf WLAN beobachtet der ``OfflineDownloadManager`` selbst, sobald er hier
/// einmal Container und Client bekommen hat.
struct PhoneOfflineNachholer: ViewModifier {
    static let startVerzoegerung: Duration = .seconds(2.5)

    let connection: ConnectionManager
    let container: ModelContainer
    @Environment(\.scenePhase) private var phase
    @State private var lebensdauer = PhoneHintergrundLebensdauer()
    @State private var thumbnails = PhoneOfflineThumbnailWaermer()
    @State private var nachholTask: Task<Void, Never>?

    private var transferLaeuft: Bool {
        OfflineSyncProgress.shared.isActive || PhoneImportFortschritt.shared.istAktiv
    }

    func body(content: Content) -> some View {
        content
            .task(id: connection.apiClient.map(ObjectIdentifier.init)) { stosseAn() }
            // Ohne Netz hängt ein Lauf nur in den Fristen und zeigt „Vorbereitung…“
            // (Gerätebefund 26.10.2026). Geladene Dateien bleiben liegen; beim
            // Wiederverbinden entsteht ein neuer Client, und der `.task` oben stößt an.
            .onChange(of: connection.state.isOffline) { _, offline in
                if offline {
                    nachholTask?.cancel()
                    nachholTask = nil
                    thumbnails.stop()
                    Task { await OfflineDownloadManager.shared.cancel(grund: "Offline") }
                }
            }
            .onChange(of: phase) { _, neu in
                if neu == .active { stosseAn() }
                if neu == .background {
                    nachholTask?.cancel()
                    nachholTask = nil
                    thumbnails.stop()
                    PhoneHintergrundDienst.shared.planeNaechsteLaeufe()
                }
                lebensdauer.phasenWechsel(
                    istHintergrund: neu == .background,
                    syncLaeuft: transferLaeuft
                )
                haltBildschirmWach(syncLaeuft: transferLaeuft, aktiv: neu == .active)
            }
            .onChange(of: OfflineSyncProgress.shared.isActive) { _, _ in
                lebensdauer.syncWechsel(syncLaeuft: transferLaeuft)
                haltBildschirmWach(syncLaeuft: transferLaeuft, aktiv: phase == .active)
                if !OfflineSyncProgress.shared.isActive, !AppEnvironment.isRunningTests {
                    thumbnails.waerme(connection: connection, container: container)
                }
            }
            .onChange(of: PhoneImportFortschritt.shared.istAktiv) { _, _ in
                lebensdauer.syncWechsel(syncLaeuft: transferLaeuft)
                haltBildschirmWach(syncLaeuft: transferLaeuft, aktiv: phase == .active)
            }
            .onDisappear {
                nachholTask?.cancel()
                nachholTask = nil
                thumbnails.stop()
            }
    }

    /// Solange ein Lauf im Vordergrund lädt, dunkelt das Gerät nicht ab: Die Sperre
    /// schickte die App in den Hintergrund, wo iOS nach rund 30 s den Download
    /// abbrach (Gerätebefund 24.10.2026, Protokoll „abgebrochen“).
    private func haltBildschirmWach(syncLaeuft: Bool, aktiv: Bool) {
        UIApplication.shared.isIdleTimerDisabled = PhoneBildschirmWach.soll(syncLaeuft: syncLaeuft, aktiv: aktiv)
    }

    private func stosseAn() {
        guard !AppEnvironment.isRunningTests, connection.state.isConnected,
              connection.apiClient != nil else { return }
        nachholTask?.cancel()
        let c = container
        // Kurz warten, damit der initiale Foto-Feed und die Albenliste beim Start
        // Vorrang gegenüber der Hintergrund-/Offline-Auflösung haben.
        nachholTask = Task {
            try? await Task.sleep(for: Self.startVerzoegerung)
            guard !Task.isCancelled,
                  connection.state.isConnected,
                  let activeClient = connection.apiClient else { return }
            await OfflineDownloadManager.shared.nachholen(container: c, apiClient: activeClient)
            // Auch ohne Lauf (Cooldown): Vermerke von vor diesem Vorwärmer haben noch
            // keine Thumbnails im Cache.
            thumbnails.waerme(connection: connection, container: c)
        }
    }
}

/// Wann der Bildschirm wach bleiben soll. Eigener Typ, damit die Regel prüfbar ist —
/// ein dauerhaft gesetzter `isIdleTimerDisabled` frisst den Akku.
enum PhoneBildschirmWach {
    static func soll(syncLaeuft: Bool, aktiv: Bool) -> Bool { syncLaeuft && aktiv }
}
