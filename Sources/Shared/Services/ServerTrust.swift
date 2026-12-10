import CryptoKit
import Foundation
import Security

/// Verwaltung selbstsignierter oder nicht systemvertrauter Server-Zertifikate per Leaf-DER-SHA-256-Pinning.
///
/// Das System prüft jedes Zertifikat zuerst (`SecTrustEvaluateWithError`). Widerrufene Zertifikate
/// (`errSecCertificateRevoked`) werden unter keinen Umständen akzeptiert. Nur wenn das System ein
/// Zertifikat aus einem Grund ablehnt, den ein eigenes Server-Zertifikat haben kann (unbekannte CA,
/// anderer Hostname, abgelaufen), wird der SHA-256-Fingerabdruck seines Leaf-DER mit dem für
/// `host:port` hinterlegten Pin verglichen.
enum ServerTrust {

    /// Schlüssel in ``KeychainStore`` für das JSON-Dictionary `[origin: sha256]`.
    static let storeKey = "trustedCertificates"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var trusted: [String: String] = [:]

    private static func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Pinning & Normalisierung

    /// Normalisiert einen Server auf `host:port` (ohne Pfad oder Query), kleingeschrieben.
    static func origin(_ server: URL) -> String? {
        OriginCertificatePinning.origin(for: server)
    }

    /// Hinterlegt `certificate` (SHA-256-Fingerabdruck) als Pin für `server`, oder entfernt
    /// den Pin bei `nil` bzw. ungültigem Fingerabdruck.
    static func trust(_ certificate: String?, for server: URL) {
        guard let origin = origin(server) else { return }
        let fingerprint = certificate.flatMap(normalized)
        withLock {
            trusted[origin] = fingerprint
        }
    }

    /// Der für `server` gepinnte SHA-256-Fingerabdruck (`AB:CD:…`) oder `nil`.
    static func certificate(for server: URL) -> String? {
        guard let origin = origin(server) else { return nil }
        return withLock { trusted[origin] }
    }

    /// Vergisst alle im Speicher gehaltenen Zertifikat-Pins (z. B. beim Abmelden).
    static func forgetAll() {
        withLock { trusted.removeAll() }
    }

    /// Alle derzeit im Speicher gehaltenen Pins als `[origin: sha256]`.
    static func allTrusted() -> [String: String] {
        withLock { trusted }
    }

    /// Normalisiert eine Fingerabdruck-Eingabe (optional mit `sha256 Fingerprint=`-Präfix,
    /// Doppelpunkten, Leerzeichen oder Zeilenumbrüchen) auf Großbuchstaben in `AB:CD:…`-Form.
    static func normalized(_ text: String) -> String? {
        OriginCertificatePinning.normalizeSHA256(text)
    }

    /// SHA-256-Fingerabdruck eines DER-Zertifikats in `AB:CD:…`-Form.
    static func fingerprint(of der: Data) -> String {
        OriginCertificatePinning.fingerprint(of: der)
    }

    // MARK: - Persistenz (KeychainStore)

    /// Lädt gespeicherte Zertifikat-Pins aus ``KeychainStore`` in den Speicher.
    static func loadFromStore() {
        guard let raw = KeychainStore.read(key: storeKey),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            withLock { trusted.removeAll() }
            return
        }
        var validated: [String: String] = [:]
        for (origin, fp) in decoded {
            let key = origin.lowercased()
            if !key.isEmpty, let clean = normalized(fp) {
                validated[key] = clean
            }
        }
        withLock { trusted = validated }
    }

    /// Sichert alle aktuellen Zertifikat-Pins als JSON-Dictionary in ``KeychainStore``.
    static func saveToStore() {
        let snapshot = withLock { trusted }
        if snapshot.isEmpty {
            KeychainStore.delete(key: storeKey)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        KeychainStore.save(key: storeKey, value: json)
    }

    /// Entfernt gespeicherte Zertifikat-Pins aus ``KeychainStore``.
    static func clearStore() {
        KeychainStore.delete(key: storeKey)
    }

    // MARK: - URLAuthenticationChallenge

    /// Antwortet auf eine Server-Trust-Challenge: erst System-Trust, nie widerrufene Zertifikate,
    /// sonst Vergleich des Leaf-DER-SHA-256 gegen den gepinnten Wert für `host:port`.
    static func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        OriginCertificatePinning.evaluate(challenge: challenge, pinsByOrigin: allTrusted())
    }

    /// Wertet einen konkreten `SecTrust` für `host:port` aus.
    static func answer(
        trust: SecTrust,
        host: String,
        port: Int
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        OriginCertificatePinning.evaluate(trust: trust, host: host, port: port, pinsByOrigin: allTrusted())
    }

    /// Eigenständiger Session-Delegat für Aufrufer ohne ``SichereWeiterleitung``.
    final class Delegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            ServerTrust.answer(challenge)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            ServerTrust.answer(challenge)
        }
    }

    static let delegate = Delegate()

    /// Erzeugt eine `URLSession` mit Zertifikat-Pinning-Delegat.
    static func session(_ configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - Abgelehntes Zertifikat

    /// Vom System abgelehntes Server-Zertifikat samt Metadaten für die Rückfrage an den Nutzer.
    struct Refused: LocalizedError, Sendable, Equatable {
        let server: URL
        let der: Data
        let otherName: Bool
        let trustedUntilNow: String?
        let subjectSummary: String?
        let issuerSummary: String?
        let notBefore: Date?
        let notAfter: Date?
        let isSelfSigned: Bool

        var sha256: String { ServerTrust.fingerprint(of: der) }

        var host: String {
            let name = server.host() ?? server.absoluteString
            return server.port.map { "\(name):\($0)" } ?? name
        }

        var isExpired: Bool {
            isExpired(at: .now)
        }

        func isExpired(at date: Date) -> Bool {
            guard let notAfter else { return false }
            return notAfter < date
        }

        var errorDescription: String? {
            String(localized: "The server's certificate isn't trusted.")
        }

        init(
            server: URL,
            der: Data,
            otherName: Bool,
            trustedUntilNow: String?
        ) {
            self.server = server
            self.der = der
            self.otherName = otherName
            self.trustedUntilNow = trustedUntilNow

            let parsed = X509CertificateParser.parse(der)
            let secCert = SecCertificateCreateWithData(nil, der as CFData)
            let secSubject = secCert.flatMap { SecCertificateCopySubjectSummary($0) as String? }

            let nonEmpty: (String?) -> String? = { value in
                guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else { return nil }
                return trimmed
            }

            self.subjectSummary = nonEmpty(secSubject) ?? nonEmpty(parsed?.subjectSummary)
            self.issuerSummary = nonEmpty(parsed?.issuerSummary)
            self.notBefore = parsed?.notBefore
            self.notAfter = parsed?.notAfter

            if let secCert,
               let issuerSeq = SecCertificateCopyNormalizedIssuerSequence(secCert) as Data?,
               let subjectSeq = SecCertificateCopyNormalizedSubjectSequence(secCert) as Data? {
                self.isSelfSigned = issuerSeq == subjectSeq
            } else {
                self.isSelfSigned = parsed?.isSelfSigned ?? false
            }
        }
    }

    /// Extrahiert das abgelehnte Server-Zertifikat aus einem `URLError`, sofern noch nicht gepinnt.
    static func refused(in error: Error) -> Refused? {
        if let refused = error as? Refused { return refused }
        guard let urlError = error as? URLError,
              let trust = urlError.failureURLPeerTrust,
              let failing = urlError.failingURL,
              var parts = URLComponents(url: failing, resolvingAgainstBaseURL: false),
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        guard let server = parts.url else { return nil }
        let pinned = certificate(for: server)
        guard pinned != fingerprint(of: der) else { return nil }
        return Refused(
            server: server,
            der: der,
            otherName: madeForAnotherName(trust),
            trustedUntilNow: pinned
        )
    }

    /// Ob ein Fehler von einem abgelehnten Server-Zertifikat stammt.
    static func isRefusal(_ error: Error) -> Bool {
        if error is Refused { return true }
        if let urlError = error as? URLError, urlError.failureURLPeerTrust != nil { return true }
        return isCertificateError(error)
    }

    /// Ob ein `NSError` einen TLS-Zertifikatsfehler aus `NSURLErrorDomain` meldet.
    static func isCertificateError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid,
            NSURLErrorClientCertificateRejected,
            NSURLErrorClientCertificateRequired,
        ].contains(nsError.code)
    }

    // MARK: - Private Security Helpers

    private static func leafDER(_ trust: SecTrust) -> Data? {
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }

    /// Prüft über die Auswertungsdetails von `SecTrustCopyResult`, ob der Hostname nicht passt.
    private static func madeForAnotherName(_ trust: SecTrust) -> Bool {
        _ = SecTrustEvaluateWithError(trust, nil)
        guard let result = SecTrustCopyResult(trust) as? [String: Any],
              let details = result["TrustResultDetails"] as? [[String: Any]] else {
            return false
        }
        return details.first?["SSLHostname"] != nil
    }
}

// MARK: - Plattformneutraler ASN.1/DER X.509-Parser

/// Liest Aussteller, Inhaber, Gültigkeitsdaten und SANs direkt aus X.509-DER, damit macOS und iOS
/// (`ImmichShared`) identische Zertifikatsdetails liefern — auf iOS fehlt `SecCertificateCopyValues`.
private enum X509CertificateParser {
    struct Parsed {
        let subjectSummary: String?
        let issuerSummary: String?
        let notBefore: Date?
        let notAfter: Date?
        let isSelfSigned: Bool
    }

    private static let tagSequence: UInt8 = 0x30
    private static let tagSet: UInt8 = 0x31
    private static let tagObjectIdentifier: UInt8 = 0x06
    private static let tagBoolean: UInt8 = 0x01
    private static let tagInteger: UInt8 = 0x02
    private static let tagOctetString: UInt8 = 0x04
    private static let tagUTCTime: UInt8 = 0x17
    private static let tagGeneralizedTime: UInt8 = 0x18

    private static let oidCommonName: [UInt8] = [0x55, 0x04, 0x03]
    private static let oidOrganization: [UInt8] = [0x55, 0x04, 0x0A]
    private static let oidOrganizationalUnit: [UInt8] = [0x55, 0x04, 0x0B]
    private static let oidSubjectAltName: [UInt8] = [0x55, 0x1D, 0x11]

    static func parse(_ der: Data) -> Parsed? {
        let bytes = Array(der)
        let whole = bytes[bytes.startIndex..<bytes.endIndex]
        guard let (certificate, _) = expect(whole, tag: tagSequence),
              let (tbs, _) = expect(certificate, tag: tagSequence) else {
            return nil
        }

        var rest = tbs
        // Optionales version [0] EXPLICIT
        if let (tag, _, after) = element(rest), tag == 0xA0 {
            rest = after
        }
        guard let (_, afterSerial) = expect(rest, tag: tagInteger),
              let (_, afterSignature) = expect(afterSerial, tag: tagSequence),
              let (issuer, afterIssuer) = expect(afterSignature, tag: tagSequence),
              let (validity, afterValidity) = expect(afterIssuer, tag: tagSequence),
              let (subject, afterSubject) = expect(afterValidity, tag: tagSequence),
              let (_, afterKey) = expect(afterSubject, tag: tagSequence) else {
            return nil
        }

        let times = elements(validity).map { parseTime(tag: $0.0, contents: $0.1) }
        let notBefore = times.first ?? nil
        let notAfter = times.dropFirst().first ?? nil

        let sanNames = elements(afterKey)
            .first { $0.0 == 0xA3 }
            .flatMap { alternativeNames($0.1) } ?? []

        let subjectSummary = readableName(subject) ?? (sanNames.isEmpty ? nil : sanNames.joined(separator: ", "))
        let issuerSummary = readableName(issuer)

        return Parsed(
            subjectSummary: subjectSummary,
            issuerSummary: issuerSummary,
            notBefore: notBefore,
            notAfter: notAfter,
            isSelfSigned: issuer.elementsEqual(subject)
        )
    }

    private static func element(_ input: ArraySlice<UInt8>) -> (UInt8, ArraySlice<UInt8>, ArraySlice<UInt8>)? {
        guard let tag = input.first else { return nil }
        // Nur kurze Tags der äußeren X.509-Struktur
        guard (tag & 0x1F) != 0x1F else { return nil }
        let afterTag = input.dropFirst()
        guard let firstLen = afterTag.first else { return nil }
        let afterFirstLen = afterTag.dropFirst()

        let length: Int
        let bodyStart: ArraySlice<UInt8>
        if firstLen < 0x80 {
            length = Int(firstLen)
            bodyStart = afterFirstLen
        } else {
            let count = Int(firstLen & 0x7F)
            guard count > 0, count <= 4, afterFirstLen.count >= count else { return nil }
            var acc = 0
            for byte in afterFirstLen.prefix(count) {
                acc = (acc << 8) | Int(byte)
            }
            length = acc
            bodyStart = afterFirstLen.dropFirst(count)
        }
        guard length >= 0, bodyStart.count >= length else { return nil }
        let splitIdx = bodyStart.index(bodyStart.startIndex, offsetBy: length)
        return (tag, bodyStart[..<splitIdx], bodyStart[splitIdx...])
    }

    private static func expect(_ input: ArraySlice<UInt8>, tag: UInt8) -> (ArraySlice<UInt8>, ArraySlice<UInt8>)? {
        guard let (found, contents, rest) = element(input), found == tag else { return nil }
        return (contents, rest)
    }

    private static func elements(_ input: ArraySlice<UInt8>) -> [(UInt8, ArraySlice<UInt8>)] {
        var result: [(UInt8, ArraySlice<UInt8>)] = []
        var cursor = input
        while let (tag, contents, rest) = element(cursor) {
            result.append((tag, contents))
            cursor = rest
        }
        return result
    }

    private static func readableName(_ name: ArraySlice<UInt8>) -> String? {
        var commonName: String?
        var organization: String?
        var organizationalUnit: String?

        for (tag, setSlice) in elements(name) where tag == tagSet {
            for (attrTag, attrSlice) in elements(setSlice) where attrTag == tagSequence {
                guard let (oid, rest) = expect(attrSlice, tag: tagObjectIdentifier),
                      let (valTag, value, _) = element(rest),
                      let text = decodeString(tag: valTag, value: value) else {
                    continue
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if oid.elementsEqual(oidCommonName), commonName == nil {
                    commonName = trimmed
                } else if oid.elementsEqual(oidOrganization), organization == nil {
                    organization = trimmed
                } else if oid.elementsEqual(oidOrganizationalUnit), organizationalUnit == nil {
                    organizationalUnit = trimmed
                }
            }
        }
        return commonName ?? organization ?? organizationalUnit
    }

    private static func decodeString(tag: UInt8, value: ArraySlice<UInt8>) -> String? {
        let data = Data(value)
        switch tag {
        case 0x0C, 0x13, 0x16: // UTF8String, PrintableString, IA5String
            return String(data: data, encoding: .utf8)
        case 0x14: // TeletexString / T61String
            return String(data: data, encoding: .isoLatin1)
        case 0x1E: // BMPString (UTF-16BE)
            return String(data: data, encoding: .utf16BigEndian)
        default:
            return nil
        }
    }

    private static func parseTime(tag: UInt8, contents: ArraySlice<UInt8>) -> Date? {
        guard let raw = String(data: Data(contents), encoding: .ascii),
              raw.hasSuffix("Z") else {
            return nil
        }
        let body = String(raw.dropLast())
        let yearDigits: Int
        switch tag {
        case tagUTCTime:
            yearDigits = 2
        case tagGeneralizedTime:
            yearDigits = 4
        default:
            return nil
        }
        guard body.count >= yearDigits + 8,
              body.allSatisfy(\.isASCII),
              body.allSatisfy(\.isNumber) else {
            return nil
        }

        let yearStr = String(body.prefix(yearDigits))
        let rest = String(body.dropFirst(yearDigits))
        guard let rawYear = Int(yearStr) else { return nil }
        let year = tag == tagUTCTime ? (rawYear >= 50 ? 1900 + rawYear : 2000 + rawYear) : rawYear

        guard rest.count == 10 || rest.count == 8 else { return nil }
        let chars = Array(rest)
        func pair(_ offset: Int) -> Int? {
            guard offset + 1 < chars.count else { return nil }
            return Int(String(chars[offset...offset + 1]))
        }
        guard let month = pair(0),
              let day = pair(2),
              let hour = pair(4),
              let minute = pair(6) else {
            return nil
        }
        let second = rest.count == 10 ? (pair(8) ?? -1) : 0
        guard (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = calendar.date(from: components) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else {
            return nil
        }
        return date
    }

    private static func alternativeNames(_ extensions: ArraySlice<UInt8>) -> [String]? {
        guard let (list, _) = expect(extensions, tag: tagSequence) else { return nil }
        for (extTag, extSlice) in elements(list) where extTag == tagSequence {
            guard let (oid, afterOid) = expect(extSlice, tag: tagObjectIdentifier),
                  oid.elementsEqual(oidSubjectAltName) else {
                continue
            }
            var rest = afterOid
            if let (boolTag, _, afterBool) = element(rest), boolTag == tagBoolean {
                rest = afterBool
            }
            guard let (value, _) = expect(rest, tag: tagOctetString),
                  let (generalNames, _) = expect(value, tag: tagSequence) else {
                continue
            }
            var names: [String] = []
            for (nameTag, nameSlice) in elements(generalNames) {
                switch (nameTag, nameSlice.count) {
                case (0x82, _):
                    if let dns = String(data: Data(nameSlice), encoding: .utf8), !dns.isEmpty {
                        names.append(dns)
                    }
                case (0x87, 4):
                    let o = Array(nameSlice)
                    names.append("\(o[0]).\(o[1]).\(o[2]).\(o[3])")
                case (0x87, 16):
                    let bytes = Array(nameSlice)
                    let groups = stride(from: 0, to: 16, by: 2).map { i in
                        String(format: "%x", (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1]))
                    }
                    names.append(groups.joined(separator: ":"))
                default:
                    break
                }
            }
            return names
        }
        return nil
    }
}
