import Foundation

/// Wiederholbarkeitsklasse einer HTTP-Anfrage.
enum RetryClass: Sendable {
    /// Idempotente Anfragen (GET, idempotente PUTs, lesende Suchen): dürfen auch nach
    /// bereits gesendetem Request wiederholt werden (inkl. 502/503/504, `.timedOut`
    /// und Keep-Alive-Abriss).
    case freely
    /// Nicht-idempotente oder zustandsändernde Anfragen (POST-Erzeugung, DELETE,
    /// relative Mutationen): dürfen nur bei `429` sowie eindeutigen
    /// Vor-Versand-Verbindungsfehlern wiederholt werden.
    case onlyUnsent
}

/// Parst HTTP `Retry-After`-Headerwerte (ganze Sekunden oder RFC-7231/IMF-fixdate HTTP-Date).
enum RetryAfterParser {
    private static let formatterLock = NSLock()
    private static let imfFixdateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        formatter.isLenient = false
        return formatter
    }()

    /// Parst `Retry-After` als nicht-negative Wartezeit in Sekunden, gedeckelt auf `maxDelay`.
    /// Liefert `nil` bei fehlenden, ungültigen oder negativen Werten (inkl. vergangener HTTP-Daten).
    static func parse(
        _ headerValue: String?,
        now: Date = Date(),
        maxDelay: TimeInterval = 60
    ) -> TimeInterval? {
        guard maxDelay >= 0,
              let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }

        // 1. Ganze Sekunden (z. B. "120") — keine Vorzeichen oder Nachkommastellen.
        if raw.allSatisfy(\.isASCII), raw.allSatisfy(\.isNumber), let seconds = Int(raw), seconds >= 0 {
            return min(TimeInterval(seconds), maxDelay)
        }

        // Negative Zahlen oder Dezimalzahlen (z. B. "-5", "1.5") sind ungültig.
        if Double(raw) != nil {
            return nil
        }

        // 2. RFC-7231 / IMF-fixdate HTTP-Date (z. B. "Wed, 21 Oct 2015 07:28:00 GMT")
        let parsedDate: Date? = formatterLock.withLock {
            imfFixdateFormatter.date(from: raw)
        }
        guard let targetDate = parsedDate else {
            return nil
        }
        let delta = targetDate.timeIntervalSince(now)
        guard delta >= 0 else {
            return nil
        }
        return min(delta, maxDelay)
    }
}

/// Entscheidet zentral, ob eine fehlgeschlagene HTTP-Anfrage wiederholt wird und wie lange
/// vor dem nächsten Versuch gewartet werden soll.
struct RequestRetryPolicy: Sendable {
    let maxAttempts: Int
    let maxDelay: TimeInterval
    let baseBackoffs: [TimeInterval]

    init(
        maxAttempts: Int = 3,
        maxDelay: TimeInterval = 60,
        baseBackoffs: [TimeInterval] = [0.35, 1.0]
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.maxDelay = max(0, maxDelay)
        self.baseBackoffs = baseBackoffs.isEmpty ? [0.35, 1.0] : baseBackoffs
    }

    /// Entscheidet anhand des Ergebnisses von Versuch `attempt` (0-basiert), ob und nach
    /// welcher Wartezeit ein weiterer Versuch gestartet werden darf.
    /// Liefert `nil`, wenn nicht wiederholt werden darf oder `maxAttempts` erschöpft ist.
    func retryDelay(
        statusCode: Int? = nil,
        retryAfterHeader: String? = nil,
        error: Error? = nil,
        attempt: Int,
        retryClass: RetryClass,
        now: Date = Date()
    ) -> TimeInterval? {
        guard attempt >= 0, attempt + 1 < maxAttempts else {
            return nil
        }

        if let error {
            if Self.isCancellation(error) {
                return nil
            }
            guard Self.isRetryableTransportError(error, retryClass: retryClass) else {
                return nil
            }
            return backoffDelay(for: attempt)
        }

        if let statusCode {
            switch statusCode {
            case 429:
                if let parsed = RetryAfterParser.parse(retryAfterHeader, now: now, maxDelay: maxDelay) {
                    return parsed
                }
                return min(maxDelay, pow(2.0, Double(attempt)))
            case 502, 503, 504:
                guard retryClass == .freely else { return nil }
                return backoffDelay(for: attempt)
            default:
                return nil
            }
        }

        return nil
    }

    private func backoffDelay(for attempt: Int) -> TimeInterval {
        if attempt < baseBackoffs.count {
            return min(maxDelay, max(0, baseBackoffs[attempt]))
        }
        let lastBase = max(0.35, baseBackoffs.last ?? 1.0)
        let extraExponent = attempt - (baseBackoffs.count - 1)
        return min(maxDelay, lastBase * pow(2.0, Double(extraExponent)))
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error, isCancellation(underlying) {
            return true
        }
        return false
    }

    private static func isPreSendConnectionError(_ code: URLError.Code) -> Bool {
        switch code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    private static func isKeepAliveOrTimeoutError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .networkConnectionLost, .timedOut:
                return true
            default:
                break
            }
        }
        if let posixError = error as? POSIXError, posixError.code == .ECONNRESET {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ECONNRESET) {
            return true
        }
        if nsError.domain == NSURLErrorDomain &&
            (nsError.code == NSURLErrorNetworkConnectionLost || nsError.code == NSURLErrorTimedOut) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
           isKeepAliveOrTimeoutError(underlying) {
            return true
        }
        return false
    }

    private static func isRetryableTransportError(_ error: Error, retryClass: RetryClass) -> Bool {
        if let urlError = error as? URLError, isPreSendConnectionError(urlError.code) {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            if isPreSendConnectionError(code) {
                return true
            }
        }

        switch retryClass {
        case .freely:
            return isKeepAliveOrTimeoutError(error)
        case .onlyUnsent:
            return false
        }
    }
}
