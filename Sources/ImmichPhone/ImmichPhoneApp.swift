import Nuke
import SwiftUI

@main
struct ImmichPhoneApp: App {

    /// Nur für eine einzige Sache da: die Zweitbildschirm-Szene anzumelden.
    /// SwiftUI kennt keinen Szenentyp für externe Bildschirme, also muss die
    /// Konfiguration über einen `UIApplicationDelegate` kommen — die
    /// Begründung, warum das ohne `UIApplicationSceneManifest` auskommt, steht
    /// bei ``PhoneAppDelegat``.
    @UIApplicationDelegateAdaptor(PhoneAppDelegat.self) private var appDelegat

    @State private var connectionManager: ConnectionManager
    private let colorwayStore = PhoneColorwayStore.shared

    init() {
        // Kontowechsel leert Store, Offline-Dateien und Rasterindex, bevor der neue
        // Client die Oberfläche erreicht. Fotos- und Entdecken-Reiter leert
        // `PhoneRootView` auf `.kontoGewechselt` — sie hängen dort als `@State`.
        let connection = ConnectionManager()
        connection.beiKontoWechsel = { [weak connection] in
            await AccountDataPurge.kontoGewechselt(container: PhoneModelContainer.shared)
            if let connection {
                await PhoneDriveService.shared.syncConfiguration(connection: connection)
            }
        }
        PhoneHintergrundDienst.shared.konfiguriere(connection: connection, container: PhoneModelContainer.shared)
        _connectionManager = State(initialValue: connection)

        // Der Lader ist geteilter Code; nur hier bekommt er die Wahl je Album.
        // Ohne diese Zeile lüde auch das Telefon Originale, wie der Mac.
        Task {
            await OfflineDownloadManager.shared.setzeWahlQuelle { OfflineWahlSpeicher().wahl(fuer: $0) }
            // Ebenso die vom Nutzer gezogene Ladereihenfolge der Seite „Offline“.
            await OfflineDownloadManager.shared.setzeReihenfolgeQuelle { eintraege in
                OfflineReihenfolge().sortiert(eintraege, pinId: \.pinId, kind: \.kind, pinnedAt: \.pinnedAt).map(\.pinId)
            }
        }
        // Am Mac räumt `evictExpired` (über die SyncEngine) abgebrochene Downloads
        // weg; das Telefon startet keine SyncEngine, die `.tmp`-Reste blieben also
        // für immer liegen. Abseits des MainActors: die Aufzählung geht über die
        // ganze Offline-Ablage.
        if !AppEnvironment.isRunningTests {
            Task.detached(priority: .utility) {
                LocalFileCacheManager.removeStaleTempFiles()
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            PhoneRootView()
                .tint(colorwayStore.active.accent)
                .defaultAppStorage(AppEnvironment.defaults)
                .environment(connectionManager)
                .environment(colorwayStore)
                .modifier(PhoneOfflineNachholer(connection: connectionManager,
                                                container: PhoneModelContainer.shared))
                .modifier(PhoneDriveLifecycleModifier(connection: connectionManager,
                                                      driveService: PhoneDriveService.shared))
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    ImageCache.shared.removeAll()
                    ThumbhashDecoder.clearCache()
                    FilmLookRenderer.clearCache()
                    FarbCube.clearCache()
                    RawDevelopEngine.clearCubeCache()
                    BentoTextureLibrary.clearCache()
                    Task { await GeocoderCache.shared.clearCache() }
                }
        }
        .modelContainer(PhoneModelContainer.shared)
    }
}

private struct PhoneDriveLifecycleModifier: ViewModifier {
    let connection: ConnectionManager
    let driveService: PhoneDriveService

    func body(content: Content) -> some View {
        content
            .task {
                guard !AppEnvironment.isRunningTests else { return }
                await driveService.syncConfiguration(connection: connection)
            }
            .onChange(of: connection.state) { _, _ in
                guard !AppEnvironment.isRunningTests else { return }
                Task {
                    await driveService.syncConfiguration(connection: connection)
                }
            }
            .onChange(of: connection.isConfigured) { _, isConfigured in
                guard !AppEnvironment.isRunningTests else { return }
                Task {
                    if isConfigured {
                        await driveService.syncConfiguration(connection: connection)
                    } else {
                        await driveService.removeOnDisconnect()
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .serverRouteDidChange)) { _ in
                guard !AppEnvironment.isRunningTests else { return }
                Task {
                    await driveService.syncConfiguration(connection: connection)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .connectionDidDisconnect)) { _ in
                guard !AppEnvironment.isRunningTests else { return }
                Task {
                    await driveService.removeOnDisconnect()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kontoGewechselt)) { _ in
                guard !AppEnvironment.isRunningTests else { return }
                Task {
                    await driveService.syncConfiguration(connection: connection)
                }
            }
    }
}
