import Foundation
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import ImmichPhone

@Suite("PhonePromiseShare")
struct PhonePromiseShareTests {

    @Test("resolvedType ordnet bekannte Bild- und Video-Endungen sauber zu und verwirft Unbekanntes")
    func resolvedTypeMapping() {
        #expect(PhonePromiseShareItem.resolvedType(fileName: "IMG_001.HEIC", isVideo: false) == .heic)
        #expect(PhonePromiseShareItem.resolvedType(fileName: "photo.jpg", isVideo: false) == .jpeg)
        #expect(PhonePromiseShareItem.resolvedType(fileName: "clip.mov", isVideo: true) == .quickTimeMovie)
        #expect(PhonePromiseShareItem.resolvedType(fileName: "movie.mp4", isVideo: true) == .mpeg4Movie)
        #expect(PhonePromiseShareItem.resolvedType(fileName: "data.unknownxyz", isVideo: false) == nil)
        #expect(PhonePromiseShareItem.resolvedType(fileName: "noext", isVideo: false) == nil)
        #expect(PhonePromiseShareItem.resolvedType(fileName: nil, isVideo: true) == nil)
    }

    @Test("PhonePromiseLinkActivity.isOwn erkennt nur eigene Immich-Link-Aktionen")
    func linkActivityOwnership() {
        let create = PhonePromiseLinkActivity(kind: .create, onPerform: {})
        let add = PhonePromiseLinkActivity(kind: .add, onPerform: {})

        #expect(PhonePromiseLinkActivity.isOwn(create.activityType))
        #expect(PhonePromiseLinkActivity.isOwn(add.activityType))
        #expect(!PhonePromiseLinkActivity.isOwn(.copyToPasteboard))
        #expect(!PhonePromiseLinkActivity.isOwn(.airDrop))
        #expect(!PhonePromiseLinkActivity.isOwn(nil))
    }

    @Test("sweepOldFolders löscht nur abgelaufene ImmichShare-Ordner und schont frische sowie fremde")
    func sweepOldFoldersRespectsAgeAndPrefix() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SweepTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let oldShare = base.appendingPathComponent("ImmichShare-old")
        let freshShare = base.appendingPathComponent("ImmichShare-fresh")
        let unrelated = base.appendingPathComponent("OtherFolder-old")

        for dir in [oldShare, freshShare, unrelated] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let now = Date()
        let twoHoursAgo = now.addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: oldShare.path)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: unrelated.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: freshShare.path)

        PhonePromiseDownloads.sweepOldFolders(in: base, now: now)

        #expect(!FileManager.default.fileExists(atPath: oldShare.path))
        #expect(FileManager.default.fileExists(atPath: freshShare.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test("close lehnt spätere Abrufe mit CancellationError ab und räumt den Temp-Ordner ab")
    func closeCancelsAndRejectsFutureRequests() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PromiseClose-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let downloads = PhonePromiseDownloads(
            apiClient: nil,
            modelContainer: nil,
            base: base,
            report: { _ in }
        )
        downloads.close()

        let item = PhonePromiseShareItem(id: "asset-1", isVideo: false, originalFileName: "test.jpg", type: .jpeg)
        let provider = downloads.provider(item)
        let failed: Bool = await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.jpeg.identifier, options: nil) { _, error in
                continuation.resume(returning: error != nil)
            }
        }
        #expect(failed)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        #expect(contents.isEmpty)
    }

    @Test("Remote-Download liefert Originaldatei bei HTTP 200 und räumt bei removeFiles auf")
    func remoteDownloadAndCleanup() async throws {
        let host = "promise-share-test.local"
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0x03, 0x04])
        OrteMockURLProtocol.registriere(host: host) { request, _ in
            if request.url?.path.contains("/original") == true {
                return (200, bytes)
            }
            return (404, Data())
        }
        defer { OrteMockURLProtocol.entferne(host: host) }

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PromiseDL-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let client = OrteMockURLProtocol.client(host: host)
        let downloads = PhonePromiseDownloads(
            apiClient: client,
            modelContainer: nil,
            base: base,
            report: { _ in }
        )
        defer { downloads.close() }

        let item = PhonePromiseShareItem(id: "asset-dl", isVideo: false, originalFileName: "urlaub.jpg", type: .jpeg)
        let provider = downloads.provider(item)
        let loadedData: Data? = await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.jpeg.identifier, options: nil) { result, _ in
                if let url = result as? URL {
                    continuation.resume(returning: try? Data(contentsOf: url))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        #expect(loadedData == bytes)

        downloads.removeFiles()
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        #expect(remaining.isEmpty)
    }
}
