import CoreGraphics
import FileProvider
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import ImmichPhone

@Suite("iOS-Erweiterungen (File Provider & iMessage)")
@MainActor
struct PhoneExtensionsTests {

    // MARK: - MessagesThumbnailLoader

    @Test("MessagesThumbnailLoader hält 24-MB-Speicherbudget und skaliert per ImageIO herunter")
    func thumbnailLoaderDownsamplingAndBudget() async throws {
        #expect(MessagesThumbnailLoader.defaultMemoryCostLimit == 24 * 1024 * 1024)

        let loader = MessagesThumbnailLoader()
        #expect(loader.memoryCostLimit == 24 * 1024 * 1024)

        let largeData = try Self.makeTestPNGData(width: 2400, height: 1200)
        let downsampled = MessagesThumbnailLoader.downsample(data: largeData, maxPixelSize: 200)
        #expect(downsampled != nil)

        if let cgImage = downsampled?.cgImage {
            #expect(max(cgImage.width, cgImage.height) == 200)
            #expect(cgImage.width == 200)
            #expect(cgImage.height == 100)
        } else {
            Issue.record("Erwartete CGImage nach ImageIO-Downsampling")
        }

        // Cache-Hit vermeidet zweiten Fetch
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() {
                lock.lock()
                count += 1
                lock.unlock()
            }
        }
        let fetchCounter = Counter()
        let first = await loader.thumbnail(for: "asset-img-1", maxPixelSize: 160) { _ in
            fetchCounter.increment()
            return largeData
        }
        let second = await loader.thumbnail(for: "asset-img-1", maxPixelSize: 160) { _ in
            fetchCounter.increment()
            return largeData
        }

        #expect(first != nil)
        #expect(second != nil)
        #expect(fetchCounter.count == 1)
        #expect(loader.cachedImage(for: "asset-img-1", maxPixelSize: 160) != nil)
        #expect(first?.cgImage.map { max($0.width, $0.height) == 160 } == true)

        loader.clearCache()
        #expect(loader.cachedImage(for: "asset-img-1", maxPixelSize: 160) == nil)
        #expect(MessagesThumbnailLoader.downsample(data: Data([0x00, 0x01, 0x02]), maxPixelSize: 120) == nil)
    }

    // MARK: - FileProviderSharedConfig Roundtrip

    @Test("FileProviderSharedConfigStore speichert, lädt und löscht alle Felder vollständig")
    func sharedConfigRoundtripAndClear() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fp-config-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let updatedAt = Date(timeIntervalSince1970: 1_780_000_000)
        let original = FileProviderSharedConfig(
            serverURL: "https://immich.local:2283",
            externalServerURL: "https://photos.example.com",
            activeServerURL: "https://photos.example.com",
            apiKey: "secret-api-key",
            updatedAt: updatedAt,
            maxPeopleCount: 50,
            hostThumbnailCachePath: nil,
            uploadEnabled: true,
            uploadFoldersAsAlbums: true,
            webLinksEnabled: false,
            trustedCertificateSHA256: "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99",
            sessionToken: "oauth-session-token"
        )

        try FileProviderSharedConfigStore.save(original, to: tempDir)
        let loaded = FileProviderSharedConfigStore.load(from: tempDir)
        #expect(loaded == original)

        let candidates = loaded?.candidateBaseURLs ?? []
        #expect(candidates.map(\.absoluteString) == [
            "https://photos.example.com",
            "https://immich.local:2283",
        ])

        let markerFile = tempDir.appendingPathComponent(FileProviderSharedConfigStore.nameStoreFileName)
        try Data("{}".utf8).write(to: markerFile)
        FileProviderSharedConfigStore.clear(in: tempDir)
        #expect(FileProviderSharedConfigStore.load(from: tempDir) == nil)
        #expect(!FileManager.default.fileExists(atPath: markerFile.path))
    }

    // MARK: - PhoneDriveService Config-Bau & Einstellungen

    @Test("PhoneDriveService Konstanten, Config-Bau (inkl. OAuth & ServerTrust) und State-Persistenz")
    func phoneDriveServiceConfigBuildAndState() async throws {
        #expect(PhoneDriveService.appGroupIdentifier == "group.com.ralksta.pocketalbum")
        #expect(PhoneDriveService.domainIdentifier.rawValue == "com.ralksta.pocketalbum.immich")
        #expect(PhoneDriveService.uploadEnabledDefaultsKey == "phone.fp.uploadEnabled")

        // Ohne Server oder Zugangsdaten entsteht keine Konfiguration
        #expect(
            PhoneDriveService.buildSharedConfig(
                serverURL: "",
                externalServerURL: nil,
                activeServerURL: nil,
                apiKey: "key",
                sessionToken: nil,
                maxPeopleCount: 30,
                uploadEnabled: true,
                uploadFoldersAsAlbums: false,
                trustedCertificateSHA256: nil
            ) == nil
        )
        #expect(
            PhoneDriveService.buildSharedConfig(
                serverURL: "https://immich.example.com",
                externalServerURL: nil,
                activeServerURL: nil,
                apiKey: "   ",
                sessionToken: "  ",
                maxPeopleCount: 30,
                uploadEnabled: true,
                uploadFoldersAsAlbums: false,
                trustedCertificateSHA256: nil
            ) == nil
        )

        // ServerTrust-Fingerabdruck wird automatisch nachgeschlagen; reiner sessionToken ohne apiKey genügt
        let testURL = URL(string: "https://selfsigned.local:8443")!
        let sampleFingerprint = "01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF"
        ServerTrust.trust(sampleFingerprint, for: testURL)
        defer { ServerTrust.trust(nil, for: testURL) }

        let oauthConfig = PhoneDriveService.buildSharedConfig(
            serverURL: "https://selfsigned.local:8443",
            externalServerURL: nil,
            activeServerURL: "https://selfsigned.local:8443",
            apiKey: "",
            sessionToken: "bearer-token-123",
            maxPeopleCount: 15,
            uploadEnabled: true,
            uploadFoldersAsAlbums: true,
            trustedCertificateSHA256: nil
        )
        #expect(oauthConfig != nil)
        #expect(oauthConfig?.sessionToken == "bearer-token-123")
        #expect(oauthConfig?.apiKey == "")
        #expect(oauthConfig?.uploadEnabled == true)
        #expect(oauthConfig?.uploadFoldersAsAlbums == true)
        #expect(oauthConfig?.maxPeopleCount == 15)
        #expect(oauthConfig?.trustedCertificateSHA256 == sampleFingerprint)

        // Isolierte Instanz schreibt Konfiguration, Schalter und räumt beim Disconnect auf
        let suiteName = "PhoneExtensionsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let containerDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("phone-drive-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: containerDir) }

        let service = PhoneDriveService(
            defaults: defaults,
            containerDirectoryURL: containerDir,
            managesSystemDomain: false
        )

        let saved = await service.syncConfiguration(
            serverURL: "https://immich.example.com",
            externalServerURL: nil,
            activeServerURL: "https://immich.example.com",
            apiKey: "api-key-123",
            sessionToken: nil,
            trustedCertificateSHA256: nil,
            isConnected: true
        )
        #expect(saved?.apiKey == "api-key-123")
        #expect(FileProviderSharedConfigStore.load(from: containerDir)?.apiKey == "api-key-123")

        await service.disable()
        #expect(!service.isEnabled)
        #expect(defaults.bool(forKey: PhoneDriveService.enabledDefaultsKey) == false)

        await service.enable()
        #expect(service.isEnabled)
        #expect(defaults.bool(forKey: PhoneDriveService.enabledDefaultsKey) == true)

        defaults.set(false, forKey: PhoneDriveService.uploadEnabledDefaultsKey)
        let isolated2 = PhoneDriveService(
            defaults: defaults,
            containerDirectoryURL: containerDir,
            managesSystemDomain: false
        )
        #expect(!isolated2.uploadEnabled)

        await service.removeOnDisconnect()
        #expect(FileProviderSharedConfigStore.load(from: containerDir) == nil)
    }

    // MARK: - Hilfsmethoden

    private static func makeTestPNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.9, 0.25, 0.45, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        guard let cgImage = ctx.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return mutableData as Data
    }
}
