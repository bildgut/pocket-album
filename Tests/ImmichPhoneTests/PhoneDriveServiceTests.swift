import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ImmichPhone

private final class MockFPItem: NSObject, NSFileProviderItemProtocol {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType

    init(id: String, filename: String, contentType: UTType) {
        self.itemIdentifier = NSFileProviderItemIdentifier(id)
        self.parentItemIdentifier = .rootContainer
        self.filename = filename
        self.contentType = contentType
    }
}

private final class MockPendingEnumerator: NSObject, NSFileProviderPendingSetEnumerator, @unchecked Sendable {
    var domainVersion: NSFileProviderDomainVersion?
    var refreshInterval: TimeInterval = 0
    var isMaximumSizeReached: Bool = false

    private let pages: [[MockFPItem]]
    private let error: Error?
    private var pageIndex = 0

    init(pages: [[MockFPItem]], error: Error? = nil) {
        self.pages = pages
        self.error = error
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if let error {
            observer.finishEnumeratingWithError(error)
            return
        }
        guard pageIndex < pages.count else {
            observer.finishEnumerating(upTo: nil)
            return
        }
        let current = pages[pageIndex]
        pageIndex += 1
        observer.didEnumerate(current)
        if pageIndex < pages.count {
            let next = NSFileProviderPage(Data("page-\(pageIndex)".utf8))
            observer.finishEnumerating(upTo: next)
        } else {
            observer.finishEnumerating(upTo: nil)
        }
    }

    func invalidate() {}
}

@Suite("PhoneDriveService")
@MainActor
struct PhoneDriveServiceTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "PhoneDriveServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test("accountDigest ändert sich bei Server-URL, API-Key oder Session-Token")
    func accountDigestChangesWithCredentials() {
        let base = PhoneDriveService.accountDigest(serverURL: "https://a.example", apiKey: "k1", sessionToken: nil)
        let same = PhoneDriveService.accountDigest(serverURL: "https://a.example", apiKey: "k1", sessionToken: nil)
        let diffURL = PhoneDriveService.accountDigest(serverURL: "https://b.example", apiKey: "k1", sessionToken: nil)
        let diffKey = PhoneDriveService.accountDigest(serverURL: "https://a.example", apiKey: "k2", sessionToken: nil)
        let sessionA = PhoneDriveService.accountDigest(serverURL: "https://a.example", apiKey: "", sessionToken: "s1")
        let sessionB = PhoneDriveService.accountDigest(serverURL: "https://a.example", apiKey: "", sessionToken: "s2")

        #expect(base == same)
        #expect(base != diffURL)
        #expect(base != diffKey)
        #expect(sessionA != sessionB)
    }

    @Test("Einstellungen persistieren in isolierten Defaults")
    func settingsPersistInDefaults() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriveSvc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PhoneDriveService(
            defaults: defaults,
            containerDirectoryURL: tempDir,
            managesSystemDomain: false
        )
        let connection = ConnectionManager()

        await service.setUploadEnabled(false, connection: connection)
        #expect(service.uploadEnabled == false)
        #expect(defaults.bool(forKey: PhoneDriveService.uploadEnabledDefaultsKey) == false)

        await service.setUploadFoldersAsAlbums(true, connection: connection)
        #expect(service.uploadFoldersAsAlbums == true)
        #expect(defaults.bool(forKey: PhoneDriveService.uploadFoldersAsAlbumsDefaultsKey) == true)

        await service.setMaxPeopleCount(75, connection: connection)
        #expect(service.maxPeopleCount == 75)
        #expect(defaults.integer(forKey: PhoneDriveService.maxPeopleDefaultsKey) == 75)
    }

    @Test("lookupTrustedCertificatesByOrigin normalisiert expliziten SHA-256-Pin je Origin")
    func lookupTrustedCertificatesExplicitOverride() {
        let hex64 = String(repeating: "cd", count: 32)
        let colonFormatted = stride(from: 0, to: hex64.count, by: 2)
            .map { i in
                let start = hex64.index(hex64.startIndex, offsetBy: i)
                let end = hex64.index(start, offsetBy: 2)
                return String(hex64[start..<end]).uppercased()
            }
            .joined(separator: ":")

        let map = PhoneDriveService.lookupTrustedCertificatesByOrigin(
            activeURL: "https://primary.example.com",
            primaryURL: "https://primary.example.com",
            externalURL: "https://remote.example.com:8443",
            explicitSHA256: colonFormatted.lowercased()
        )
        #expect(map["primary.example.com:443"] == colonFormatted)
        #expect(map["remote.example.com:8443"] == colonFormatted)
    }

    @Test("PendingUploadCounter zählt Dateien über mehrere Seiten ohne Ordner und liefert 0 bei Fehlern")
    func pendingUploadCounterPaginationAndErrors() async {
        let multiPage = MockPendingEnumerator(pages: [
            [
                MockFPItem(id: "1", filename: "a.jpg", contentType: .jpeg),
                MockFPItem(id: "2", filename: "Album", contentType: .folder),
            ],
            [
                MockFPItem(id: "3", filename: "b.mov", contentType: .quickTimeMovie),
                MockFPItem(id: "4", filename: "c.heic", contentType: .heic),
            ],
        ])
        let count = await PendingUploadCounter(enumerator: multiPage).count()
        #expect(count == 3)

        let failing = MockPendingEnumerator(pages: [], error: NSError(domain: "test", code: 42))
        let errorCount = await PendingUploadCounter(enumerator: failing).count()
        #expect(errorCount == 0)
    }
}
