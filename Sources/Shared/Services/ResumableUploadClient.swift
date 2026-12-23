import CryptoKit
import Foundation
import os

// MARK: - RFC 9651 Structured Headers Helpers

/// Minimale RFC-9651-Helfer für Immichs RUFH-Upload-Header (`x-immich-asset-data`, `Repr-Digest`, `Upload-Limit`).
enum RFC9651 {
    static func byteSequence(_ data: Data) -> String {
        ":\(data.base64EncodedString()):"
    }

    static func reprDigestSHA1(_ sha1: Data) -> String {
        "sha=\(byteSequence(sha1))"
    }

    /// Kodiert druckbare ASCII-Strings als `"..."`, sonst (Umlaute, Emojis, Steuerzeichen)
    /// als RFC-9651-Display-String `%"..."` mit kleingeschriebenem `%xx`-UTF-8-Encoding.
    static func stringOrDisplayString(_ value: String) -> String {
        let isPrintableASCII = value.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value <= 0x7E
        }
        if isPrintableASCII {
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        var result = "%\""
        for byte in value.utf8 {
            if byte == 0x25 || byte == 0x22 || byte < 0x20 || byte >= 0x7F {
                result += String(format: "%%%02x", byte)
            } else {
                result.append(Character(UnicodeScalar(byte)))
            }
        }
        result += "\""
        return result
    }

    static func assetDataHeader(
        originalFileName: String,
        fileCreatedAt: String,
        fileModifiedAt: String,
        isFavorite: Bool? = nil,
        visibility: String? = nil,
        livePhotoVideoId: String? = nil,
        iCloudId: String? = nil
    ) -> String {
        var entries: [String] = [
            "original-file-name=\(stringOrDisplayString(originalFileName))",
            "file-created-at=\(stringOrDisplayString(fileCreatedAt))",
            "file-modified-at=\(stringOrDisplayString(fileModifiedAt))"
        ]
        if let isFavorite {
            entries.append("is-favorite=\(isFavorite ? "?1" : "?0")")
        }
        if let visibility, !visibility.isEmpty {
            entries.append("visibility=\(stringOrDisplayString(visibility))")
        }
        if let livePhotoVideoId, !livePhotoVideoId.isEmpty {
            entries.append("live-photo-video-id=\(stringOrDisplayString(livePhotoVideoId))")
        }
        if let iCloudId, !iCloudId.isEmpty {
            entries.append("i-cloud-id=\(stringOrDisplayString(iCloudId))")
        }
        return entries.joined(separator: ", ")
    }

    /// Liest `max-append-size=<int>` aus einem RFC-9651-Dictionary-Header (`Upload-Limit`).
    static func parseMaxAppendSize(from uploadLimitHeader: String?) -> Int? {
        guard let uploadLimitHeader else { return nil }
        for part in uploadLimitHeader.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("max-append-size=") else { continue }
            let valuePart = trimmed.dropFirst("max-append-size=".count)
                .split(separator: ";", maxSplits: 1)[0]
                .trimmingCharacters(in: .whitespaces)
            if let value = Int(valuePart), value > 0 {
                return value
            }
        }
        return nil
    }
}

// MARK: - ResumableUploadError

enum ResumableUploadError: Error, Equatable, LocalizedError {
    case unsupportedByServer
    case missingLocationHeader
    case invalidOffset(Int64)
    case httpError(Int, String?)
    case fileReadError

    var errorDescription: String? {
        switch self {
        case .unsupportedByServer:
            return "Resumable uploads are not supported by this server."
        case .missingLocationHeader:
            return "Server did not return a Location header for the resumable upload."
        case .invalidOffset(let offset):
            return "Invalid upload offset received from server: \(offset)."
        case .httpError(let code, let detail):
            if let detail, !detail.isEmpty {
                return "Upload HTTP \(code): \(detail)"
            }
            return "Upload HTTP \(code)"
        case .fileReadError:
            return "Could not read local file for resumable upload."
        }
    }
}

// MARK: - ResumableUploadClient

/// Implementiert Immich v4.0.0 Resumable Uploads über das IETF-RUFH-Protokoll (`/api/uploads`).
struct ResumableUploadClient: Sendable {
    static let defaultThresholdBytes: Int64 = 16 * 1024 * 1024
    static let defaultChunkSize: Int = 16 * 1024 * 1024
    static let interopVersion = "6"

    /// Merkt sich Server-Basis-URLs, die `/api/uploads` mit `404`/`405`/`501` abgelehnt haben
    /// (z. B. Immich v3.x), damit große Uploads dort nicht wiederholt umsonst anklopfen.
    private static let unsupportedServers = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    static func serverKey(for baseURL: URL) -> String {
        var raw = baseURL.absoluteString.lowercased()
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        return raw
    }

    static func isKnownUnsupported(baseURL: URL) -> Bool {
        let key = serverKey(for: baseURL)
        return unsupportedServers.withLock { $0.contains(key) }
    }

    static func markUnsupported(baseURL: URL) {
        let key = serverKey(for: baseURL)
        unsupportedServers.withLock { _ = $0.insert(key) }
    }

    static func clearCapabilityCache() {
        unsupportedServers.withLock { $0.removeAll() }
    }

    let baseURL: URL
    let apiKey: String
    let sessionToken: String?
    let session: URLSession
    let chunkSize: Int
    let maxResyncAttempts: Int

    init(
        baseURL: URL,
        apiKey: String = "",
        sessionToken: String? = nil,
        session: URLSession,
        chunkSize: Int = ResumableUploadClient.defaultChunkSize,
        maxResyncAttempts: Int = 3
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.sessionToken = sessionToken
        self.session = session
        self.chunkSize = max(1, chunkSize)
        self.maxResyncAttempts = max(1, maxResyncAttempts)
    }

    func uploadFile(
        fileURL: URL,
        fileName: String,
        fileCreatedAt: String,
        fileModifiedAt: String,
        isFavorite: Bool? = nil,
        visibility: String? = nil,
        livePhotoVideoId: String? = nil,
        iCloudId: String? = nil,
        onProgress: (@Sendable (_ bytesSent: Int64, _ expectedBytes: Int64) -> Void)? = nil
    ) async throws -> UploadResponse {
        if Self.isKnownUnsupported(baseURL: baseURL) {
            throw ResumableUploadError.unsupportedByServer
        }

        let totalSize = try Self.fileSize(at: fileURL)
        guard totalSize > 0 else {
            throw ResumableUploadError.fileReadError
        }

        let sha1 = try await Task.detached(priority: .utility) {
            try Self.computeSHA1(of: fileURL)
        }.value

        var activeChunkSize = chunkSize
        let firstEnd = min(totalSize, Int64(activeChunkSize))
        let firstChunk = try Self.readChunk(from: fileURL, offset: 0, length: Int(firstEnd))
        let firstIsComplete = firstEnd == totalSize

        let startURL = baseURL.appending(path: "api/uploads")
        var startRequest = URLRequest(url: startURL)
        startRequest.httpMethod = "POST"
        applyAuth(to: &startRequest)
        startRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        startRequest.setValue(String(firstChunk.count), forHTTPHeaderField: "Content-Length")
        startRequest.setValue(Self.interopVersion, forHTTPHeaderField: "Upload-Draft-Interop-Version")
        startRequest.setValue(String(totalSize), forHTTPHeaderField: "Upload-Length")
        startRequest.setValue(firstIsComplete ? "?1" : "?0", forHTTPHeaderField: "Upload-Complete")
        startRequest.setValue(RFC9651.reprDigestSHA1(sha1), forHTTPHeaderField: "Repr-Digest")
        startRequest.setValue(
            RFC9651.assetDataHeader(
                originalFileName: fileName,
                fileCreatedAt: fileCreatedAt,
                fileModifiedAt: fileModifiedAt,
                isFavorite: isFavorite,
                visibility: visibility,
                livePhotoVideoId: livePhotoVideoId,
                iCloudId: iCloudId
            ),
            forHTTPHeaderField: "x-immich-asset-data"
        )

        let (startData, startResponse) = try await session.upload(for: startRequest, from: firstChunk)
        guard let startHTTP = startResponse as? HTTPURLResponse else {
            throw ResumableUploadError.httpError(-1, "Invalid HTTP response")
        }

        switch startHTTP.statusCode {
        case 200:
            onProgress?(totalSize, totalSize)
            return try JSONDecoder().decode(UploadResponse.self, from: startData)
        case 201:
            guard let locationHeader = startHTTP.value(forHTTPHeaderField: "Location"),
                  !locationHeader.isEmpty,
                  let uploadURL = resolveLocation(locationHeader) else {
                throw ResumableUploadError.missingLocationHeader
            }
            if let serverMax = RFC9651.parseMaxAppendSize(from: startHTTP.value(forHTTPHeaderField: "Upload-Limit")) {
                activeChunkSize = min(activeChunkSize, serverMax)
            }
            var offset = firstEnd
            onProgress?(offset, totalSize)
            return try await resumeLoop(
                uploadURL: uploadURL,
                fileURL: fileURL,
                totalSize: totalSize,
                startOffset: offset,
                chunkSize: activeChunkSize,
                onProgress: onProgress
            )
        case 404, 405, 501:
            Self.markUnsupported(baseURL: baseURL)
            throw ResumableUploadError.unsupportedByServer
        default:
            let detail = ImmichValidationError.parse(from: startData)
            throw ResumableUploadError.httpError(startHTTP.statusCode, detail)
        }
    }

    // MARK: - Private

    private func resumeLoop(
        uploadURL: URL,
        fileURL: URL,
        totalSize: Int64,
        startOffset: Int64,
        chunkSize: Int,
        onProgress: (@Sendable (_ bytesSent: Int64, _ expectedBytes: Int64) -> Void)?
    ) async throws -> UploadResponse {
        var offset = startOffset
        var resyncCount = 0

        while offset < totalSize {
            try Task.checkCancellation()
            let nextEnd = min(totalSize, offset + Int64(chunkSize))
            let chunkLen = Int(nextEnd - offset)
            let isLast = nextEnd == totalSize
            let chunk = try Self.readChunk(from: fileURL, offset: offset, length: chunkLen)

            var patch = URLRequest(url: uploadURL)
            patch.httpMethod = "PATCH"
            applyAuth(to: &patch)
            patch.setValue("application/partial-upload", forHTTPHeaderField: "Content-Type")
            patch.setValue(String(chunk.count), forHTTPHeaderField: "Content-Length")
            patch.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
            patch.setValue(String(totalSize), forHTTPHeaderField: "Upload-Length")
            patch.setValue(isLast ? "?1" : "?0", forHTTPHeaderField: "Upload-Complete")

            let patchData: Data
            let patchResponse: URLResponse
            do {
                (patchData, patchResponse) = try await session.upload(for: patch, from: chunk)
            } catch let error as URLError where Self.isTransientNetworkError(error) && resyncCount < maxResyncAttempts {
                resyncCount += 1
                offset = try await fetchServerOffset(uploadURL: uploadURL, totalSize: totalSize)
                onProgress?(offset, totalSize)
                continue
            }

            guard let http = patchResponse as? HTTPURLResponse else {
                throw ResumableUploadError.httpError(-1, "Invalid HTTP response")
            }

            switch http.statusCode {
            case 200:
                onProgress?(totalSize, totalSize)
                return try JSONDecoder().decode(UploadResponse.self, from: patchData)
            case 204:
                if let serverOffset = Self.parseIntegerHeader(http.value(forHTTPHeaderField: "Upload-Offset")) {
                    guard serverOffset >= 0 && serverOffset <= totalSize else {
                        throw ResumableUploadError.invalidOffset(serverOffset)
                    }
                    offset = serverOffset
                } else {
                    offset = nextEnd
                }
                resyncCount = 0
                onProgress?(offset, totalSize)
            case 409:
                guard resyncCount < maxResyncAttempts,
                      let serverOffset = Self.parseIntegerHeader(http.value(forHTTPHeaderField: "Upload-Offset")),
                      serverOffset >= 0 && serverOffset <= totalSize else {
                    let detail = ImmichValidationError.parse(from: patchData)
                    throw ResumableUploadError.httpError(409, detail)
                }
                resyncCount += 1
                offset = serverOffset
                onProgress?(offset, totalSize)
            default:
                let detail = ImmichValidationError.parse(from: patchData)
                throw ResumableUploadError.httpError(http.statusCode, detail)
            }
        }

        // Sollte nicht erreicht werden, da der letzte Chunk mit Upload-Complete: ?1 HTTP 200 liefert.
        throw ResumableUploadError.httpError(-1, "Upload ended without completion response")
    }

    private func fetchServerOffset(uploadURL: URL, totalSize: Int64) async throws -> Int64 {
        var statusRequest = URLRequest(url: uploadURL)
        statusRequest.httpMethod = "GET"
        applyAuth(to: &statusRequest)
        let (data, response) = try await session.data(for: statusRequest)
        guard let http = response as? HTTPURLResponse else {
            throw ResumableUploadError.httpError(-1, "Invalid HTTP response")
        }
        guard (200...204).contains(http.statusCode) else {
            throw ResumableUploadError.httpError(http.statusCode, ImmichValidationError.parse(from: data))
        }
        guard let offset = Self.parseIntegerHeader(http.value(forHTTPHeaderField: "Upload-Offset")),
              offset >= 0 && offset <= totalSize else {
            throw ResumableUploadError.invalidOffset(-1)
        }
        return offset
    }

    private func applyAuth(to request: inout URLRequest) {
        if !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        } else if let sessionToken, !sessionToken.isEmpty {
            request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        }
    }

    private func resolveLocation(_ location: String) -> URL? {
        if let absolute = URL(string: location), absolute.scheme != nil {
            return absolute
        }
        return URL(string: location, relativeTo: baseURL)?.absoluteURL
    }

    private static func parseIntegerHeader(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.split(separator: ";", maxSplits: 1)[0].trimmingCharacters(in: .whitespaces)
        return Int64(trimmed)
    }

    private static func isTransientNetworkError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost:
            return true
        default:
            return false
        }
    }

    static func fileSize(at url: URL) throws -> Int64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attrs[.size] as? NSNumber)?.int64Value else {
            throw ResumableUploadError.fileReadError
        }
        return size
    }

    static func computeSHA1(of url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while true {
            guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    static func readChunk(from url: URL, offset: Int64, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw ResumableUploadError.fileReadError
        }
        return data
    }
}
