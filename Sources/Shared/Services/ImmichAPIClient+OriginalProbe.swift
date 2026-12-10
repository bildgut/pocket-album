import Foundation

/// Ergebnis der 1-Byte-Leseprobe (`Range: bytes=0-0`) auf die Originaldatei eines
/// Assets auf dem Immich-Server.
///
/// Belegt vor einer endgültigen Löschfreigabe in Apple Photos, dass der Server
/// nicht nur Metadaten + Checksum in Postgres kennt, sondern tatsächlich Bytes
/// aus dem Storage ausliefern kann.
enum OriginalByteProbeResult: Equatable, Sendable {
    case readable
    case missingOrEmpty
    case unreachable
}

extension ImmichAPIClient {

    /// Fordert das erste Byte der Originaldatei an (`GET api/assets/{id}/original`
    /// mit `Range: bytes=0-0`), um 0-Byte-Dateien oder kaputte Storage-Verweise
    /// auf dem Server vor dem Löschen in Apple Photos abzufangen.
    func probeOriginalFirstByte(id: String) async -> OriginalByteProbeResult {
        var request = URLRequest(url: originalURL(assetId: id))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        applyAuthHeaders(to: &request)

        let config = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.urlCache = nil
        let probeSession = URLSession.mitSichererWeiterleitung(config)
        defer { probeSession.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await probeSession.data(for: request)
        } catch {
            AppLogger.upload.warning("AppleDelete: Original-Probe Transportfehler für \(id): \(error.localizedDescription)")
            return .unreachable
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return .unreachable
        }

        switch httpResponse.statusCode {
        case 200, 206:
            return data.isEmpty ? .missingOrEmpty : .readable
        case 404, 410, 500:
            return .missingOrEmpty
        case 429, 502, 503, 504:
            return .unreachable
        default:
            AppLogger.upload.warning("AppleDelete: Original-Probe unerwarteter Status \(httpResponse.statusCode) für \(id)")
            return .unreachable
        }
    }
}
