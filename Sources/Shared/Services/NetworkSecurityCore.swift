import CryptoKit
import Darwin
import Foundation
import os
import Security

/// Atomares Schreiben sensibler Dateien ohne TOCTOU-Berechtigungsfenster.
///
/// Erzeugt eine neue temporäre Nachbardatei direkt mit `O_CREAT | O_EXCL | O_NOFOLLOW`
/// und Modus `0o600`, setzt auf iOS die Schutzklasse *vor* dem ersten Byte,
/// schließt sie vom Backup aus und ersetzt die Zieldatei anschließend atomar per
/// `rename(2)`.
enum ProtectedFileWriter {
    private static let maxWriteChunk = 1024 * 1024

    static func writeProtected(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let tempName = ".\(url.lastPathComponent).tmp.\(UUID().uuidString)"
        let tempURL = directory.appendingPathComponent(tempName, isDirectory: false)
        let tempPath = tempURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var descriptorClosed = false
        var renamed = false
        defer {
            if !descriptorClosed {
                Darwin.close(fd)
            }
            if !renamed {
                Darwin.unlink(tempPath)
            }
        }

        // Sicherstellen, dass eine restriktive Prozess-umask die Rechte nicht enger/weiter ließ.
        if Darwin.fchmod(fd, 0o600) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        #if !os(macOS)
        // Auf iOS die Schutzklasse vor dem Schreiben der Nutzdaten setzen, damit zu keinem
        // Zeitpunkt ungeschützte Bytes auf Platte liegen.
        try fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempPath
        )
        #endif

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var writtenTotal = 0
            while writtenTotal < rawBuffer.count {
                let remaining = rawBuffer.count - writtenTotal
                let chunkSize = min(remaining, maxWriteChunk)
                let written = Darwin.write(fd, baseAddress.advanced(by: writtenTotal), chunkSize)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if written == 0 {
                    throw POSIXError(.EIO)
                }
                writtenTotal += written
            }
        }

        if Darwin.fsync(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.close(fd) != 0 {
            descriptorClosed = true
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        descriptorClosed = true

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableTempURL = tempURL
        try mutableTempURL.setResourceValues(resourceValues)

        if Darwin.rename(tempPath, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }
}

/// Einheitliche Server-URL-Normalisierung für Haupt-App und Extensions.
///
/// Schemalose Eingaben erhalten standardmäßig `https://`. `http://` wird ohne explizites
/// Schema nur für Loopback, `.local`/mDNS, RFC1918-LAN-IPs, Link-Local-IPs sowie
/// Tailscale-CGNAT (`100.64/10`) gewählt.
enum ServerURLNormalizer {
    static func normalizeServerURL(_ raw: String) -> URL? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        if !candidate.contains("://") {
            let probe = URLComponents(string: "https://\(candidate)")
            let scheme = (probe?.host.map(isPrivateOrLocalHost) == true) ? "http" : "https"
            candidate = "\(scheme)://\(candidate)"
        }

        if let schemeEnd = candidate.range(of: "://") {
            while candidate.hasSuffix("/") && candidate.distance(from: schemeEnd.upperBound, to: candidate.endIndex) > 0 {
                candidate.removeLast()
            }
        }

        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let stripped = host
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        guard !stripped.isEmpty else { return false }

        if stripped == "localhost" || stripped == "::1" || stripped.hasSuffix(".local") {
            return true
        }
        if stripped.hasPrefix("fc") || stripped.hasPrefix("fd") || stripped.hasPrefix("fe80:") {
            return true
        }

        let octets = stripped.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        let a = octets[0]
        let b = octets[1]

        if a == 127 { return true }                          // Loopback 127.0.0.0/8
        if a == 10 { return true }                           // RFC1918 10.0.0.0/8
        if a == 172 && (16...31).contains(b) { return true } // RFC1918 172.16.0.0/12
        if a == 192 && b == 168 { return true }              // RFC1918 192.168.0.0/16
        if a == 169 && b == 254 { return true }              // Link-Local 169.254.0.0/16
        if a == 100 && (64...127).contains(b) { return true } // Tailscale CGNAT 100.64/10
        return false
    }
}

/// Host- und Port-gebundenes SHA-256-Leaf-Zertifikat-Pinning (`[host:port: sha256]`).
enum OriginCertificatePinning {
    static func origin(for server: URL) -> String? {
        guard let host = server.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = server.scheme?.lowercased() == "http" ? 80 : 443
        return "\(host):\(server.port ?? defaultPort)"
    }

    static func origin(host: String, port: Int, protocol proto: String?) -> String {
        let resolvedPort = port > 0 ? port : (proto?.lowercased() == "http" ? 80 : 443)
        return "\(host.lowercased()):\(resolvedPort)"
    }

    static func normalizeSHA256(_ text: String) -> String? {
        let digits: String
        if let equalsIndex = text.lastIndex(of: "=") {
            digits = String(text[text.index(after: equalsIndex)...])
        } else {
            digits = text
        }
        let hex = digits.filter { $0 != ":" && $0 != " " && !$0.isNewline }.uppercased()
        guard hex.count == 64,
              hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        return stride(from: 0, to: 64, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return String(hex[start..<hex.index(start, offsetBy: 2)])
        }.joined(separator: ":")
    }

    static func fingerprint(of der: Data) -> String {
        SHA256.hash(data: der)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")
    }

    static func leafDER(from trust: SecTrust) -> Data? {
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }

    static func evaluate(
        challenge: URLAuthenticationChallenge,
        pinsByOrigin: [String: String]
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        let resolvedPort = space.port > 0 ? space.port : (space.protocol?.lowercased() == "http" ? 80 : 443)
        return evaluate(trust: trust, host: space.host, port: resolvedPort, pinsByOrigin: pinsByOrigin)
    }

    static func evaluate(
        trust: SecTrust,
        host: String,
        port: Int,
        pinsByOrigin: [String: String]
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        var refusal: CFError?
        if SecTrustEvaluateWithError(trust, &refusal) {
            return (.performDefaultHandling, nil)
        }
        if let refusal, CFErrorGetCode(refusal) == Int(errSecCertificateRevoked) {
            return (.performDefaultHandling, nil)
        }
        let targetOrigin = "\(host.lowercased()):\(port)"
        guard let rawPinned = pinsByOrigin[targetOrigin],
              let expected = normalizeSHA256(rawPinned),
              let leaf = leafDER(from: trust),
              fingerprint(of: leaf) == expected else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}

/// Weiterleitungsregel: nur derselbe Host (case-insensitiv) und kein Downgrade von `https` auf `http`.
enum SafeRedirectRule {
    static func isAllowed(from oldURL: URL?, to newURL: URL?) -> Bool {
        guard let oldURL, let newURL,
              let oldHost = oldURL.host?.lowercased(),
              let newHost = newURL.host()?.lowercased(),
              oldHost == newHost else {
            return false
        }
        let oldScheme = oldURL.scheme?.lowercased()
        let newScheme = newURL.scheme?.lowercased()
        if oldScheme == "https" && newScheme != "https" {
            return false
        }
        return newScheme == "https" || newScheme == "http"
    }
}

/// Gemeinsamer `URLSession`-Delegat für Haupt-App und Extensions (Host-gebundenes Pinning + Redirect-Schutz).
final class SecureSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "SecureSession")

    private let lock = NSLock()
    private var storedPinsByOrigin: [String: String]
    private let pinsProvider: (@Sendable () -> [String: String])?

    init(pinsByOrigin: [String: String] = [:]) {
        self.storedPinsByOrigin = Self.normalizedMap(pinsByOrigin)
        self.pinsProvider = nil
    }

    init(pinsProvider: @escaping @Sendable () -> [String: String]) {
        self.storedPinsByOrigin = [:]
        self.pinsProvider = pinsProvider
    }

    func updatePinsByOrigin(_ pins: [String: String]) {
        let normalized = Self.normalizedMap(pins)
        lock.lock()
        storedPinsByOrigin = normalized
        lock.unlock()
    }

    private func currentPins() -> [String: String] {
        if let pinsProvider {
            return pinsProvider()
        }
        lock.lock()
        defer { lock.unlock() }
        return storedPinsByOrigin
    }

    private static func normalizedMap(_ pins: [String: String]) -> [String: String] {
        var clean: [String: String] = [:]
        for (origin, fp) in pins {
            let key = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty, let norm = OriginCertificatePinning.normalizeSHA256(fp) {
                clean[key] = norm
            }
        }
        return clean
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        OriginCertificatePinning.evaluate(challenge: challenge, pinsByOrigin: currentPins())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        OriginCertificatePinning.evaluate(challenge: challenge, pinsByOrigin: currentPins())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let fromURL = task.currentRequest?.url ?? response.url
        if SafeRedirectRule.isAllowed(from: fromURL, to: request.url) {
            completionHandler(request)
        } else {
            Self.logger.warning(
                "Weiterleitung abgelehnt: \(fromURL?.host ?? "?", privacy: .public) → \(request.url?.host ?? "?", privacy: .public) (\(request.url?.scheme ?? "?", privacy: .public))"
            )
            completionHandler(nil)
        }
    }
}
