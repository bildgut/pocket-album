import Foundation
import Nuke
import SwiftData
import Testing
@testable import ImmichPhone

@Suite("PhoneHintergrundUndNachholer")
@MainActor
struct PhoneHintergrundUndNachholerTests {

    @Test("PhoneCoverPrefetcher lädt URLs über Nuke-Pipeline in den Disk-Cache und lässt sich stoppen")
    func coverPrefetcherWarmsDiskCacheAndStops() async throws {
        let host = "cover-prefetch-test.local"
        let pixelData = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82
        ])
        OrteMockURLProtocol.registriere(host: host) { _, _ in
            (200, pixelData)
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OrteMockURLProtocol.self]
        var pipeConfig = ImagePipeline.Configuration()
        pipeConfig.dataLoader = DataLoader(configuration: config)
        let dataCache = try DataCache(name: "test-cover-prefetch-\(UUID().uuidString)")
        pipeConfig.dataCache = dataCache
        defer { dataCache.removeAll() }

        let pipeline = ImagePipeline(configuration: pipeConfig)
        let prefetcher = PhoneCoverPrefetcher(pipeline: pipeline)
        let targetURL = URL(string: "https://\(host)/api/assets/1/thumbnail")!

        prefetcher.warm([targetURL])
        try? await Task.sleep(for: .milliseconds(250))
        #expect(pipeline.cache.containsData(for: ImageRequest(url: targetURL)))
        prefetcher.stop()
    }

    @Test("PhoneOfflineThumbnailWaermer.stop bricht sauber ohne Verbindung ab")
    func thumbnailWaermerStopsCleanlyWhenDisconnected() throws {
        let schema = Schema([OfflinePin.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])

        let connection = ConnectionManager()
        let waermer = PhoneOfflineThumbnailWaermer()
        waermer.waerme(connection: connection, container: container)
        waermer.stop()
    }

    @Test("PhoneOfflineThumbnailWaermer dedupliziert URLs über mehrere Vermerke in Reihenfolge")
    func thumbnailWaermerDeduplicatesURLs() {
        let urls = PhoneOfflineThumbnailWaermer.urls(
            assetIds: [["a", "b"], ["b", "c"], ["a", "d"]],
            url: { URL(string: "https://example.local/\($0)")! }
        )
        #expect(urls.map(\.lastPathComponent) == ["a", "b", "c", "d"])
    }
}
