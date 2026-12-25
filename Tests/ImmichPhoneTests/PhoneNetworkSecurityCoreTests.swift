import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneNetworkSecurityCore")
struct PhoneNetworkSecurityCoreTests {

    @Test("ServerURLNormalizer ergänzt fehlende Schemata, entfernt trailing Slashes und lehnt fremde Schemata ab")
    func urlNormalizationEdgeCases() {
        #expect(
            ServerURLNormalizer.normalizeServerURL("https://photos.example.com:443///")?.absoluteString
                == "https://photos.example.com:443"
        )
        #expect(
            ServerURLNormalizer.normalizeServerURL("http://immich.local:80/api/")?.absoluteString
                == "http://immich.local:80/api"
        )
        #expect(
            ServerURLNormalizer.normalizeServerURL("immich.local:2283")?.absoluteString
                == "http://immich.local:2283"
        )
        #expect(
            ServerURLNormalizer.normalizeServerURL("photos.example.com")?.absoluteString
                == "https://photos.example.com"
        )
        #expect(
            ServerURLNormalizer.normalizeServerURL("https://photos.example.com:8443/sub/")?.absoluteString
                == "https://photos.example.com:8443/sub"
        )
        #expect(ServerURLNormalizer.normalizeServerURL("   ") == nil)
        #expect(ServerURLNormalizer.normalizeServerURL("ftp://example.com") == nil)
    }

    @Test("ServerURLNormalizer erkennt lokale und Tailscale-Hosts")
    func privateHostDetection() {
        #expect(ServerURLNormalizer.isPrivateOrLocalHost("localhost"))
        #expect(ServerURLNormalizer.isPrivateOrLocalHost("127.0.0.1"))
        #expect(ServerURLNormalizer.isPrivateOrLocalHost("192.168.1.42"))
        #expect(ServerURLNormalizer.isPrivateOrLocalHost("10.0.0.5"))
        #expect(ServerURLNormalizer.isPrivateOrLocalHost("100.100.0.10"))
        #expect(ServerURLNormalizer.isPrivateOrLocalHost("nas.local"))
        #expect(!ServerURLNormalizer.isPrivateOrLocalHost("photos.example.com"))
        #expect(!ServerURLNormalizer.isPrivateOrLocalHost("8.8.8.8"))
    }

    @Test("OriginCertificatePinning.normalizeSHA256 normiert gültige Fingerabdrücke und lehnt ungültige ab")
    func sha256Normalization() {
        let hex64 = String(repeating: "ab", count: 32)
        let withColons = stride(from: 0, to: hex64.count, by: 2)
            .map { i in
                let start = hex64.index(hex64.startIndex, offsetBy: i)
                let end = hex64.index(start, offsetBy: 2)
                return String(hex64[start..<end]).uppercased()
            }
            .joined(separator: ":")

        #expect(OriginCertificatePinning.normalizeSHA256(withColons.lowercased()) == withColons)
        #expect(OriginCertificatePinning.normalizeSHA256("  \(hex64.lowercased())  ") == withColons)
        #expect(OriginCertificatePinning.normalizeSHA256("SHA256=\(hex64.lowercased())") == withColons)
        #expect(OriginCertificatePinning.normalizeSHA256("abcd") == nil)
        #expect(OriginCertificatePinning.normalizeSHA256(String(repeating: "zz", count: 32)) == nil)
    }

    @Test("OriginCertificatePinning.origin erzeugt konsistente Origin-Schlüssel")
    func originFormatting() {
        let url = URL(string: "https://Immich.Example.COM:443/api/assets")!
        #expect(OriginCertificatePinning.origin(for: url) == "immich.example.com:443")
        #expect(OriginCertificatePinning.origin(host: "EXAMPLE.com", port: 8443, protocol: "https") == "example.com:8443")
    }

    @Test("ProtectedFileWriter schreibt Daten atomar auf Platte")
    func protectedFileWriterAtomicWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NetSec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("secret.json")
        let payload = Data("{\"ok\":true}".utf8)
        try ProtectedFileWriter.writeProtected(payload, to: target)

        let readBack = try Data(contentsOf: target)
        #expect(readBack == payload)
    }

    @Test("SafeRedirectRule blockiert Cross-Origin-Weiterleitungen und Downgrades")
    func safeRedirectRuleValidation() {
        let origin = URL(string: "https://photos.example.com/api/assets/1")!
        let sameOrigin = URL(string: "https://photos.example.com/api/assets/2")!
        let crossOrigin = URL(string: "https://evil.example.org/steal")!
        let downgrade = URL(string: "http://photos.example.com/api/assets/2")!

        #expect(SafeRedirectRule.isAllowed(from: origin, to: sameOrigin))
        #expect(!SafeRedirectRule.isAllowed(from: origin, to: crossOrigin))
        #expect(!SafeRedirectRule.isAllowed(from: origin, to: downgrade))
        #expect(!SafeRedirectRule.isAllowed(from: origin, to: nil))
    }
}
