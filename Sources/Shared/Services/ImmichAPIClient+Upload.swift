import CryptoKit
import Foundation

/// Ergebnis eines einzelnen Datei-Uploads gegen `POST /api/assets`.
struct ImmichUploadResult: Equatable, Sendable {
    let id: String
    let isDuplicate: Bool
    let status: String?
}

/// Berechnet den SHA-1-Hash einer lokalen Datei als Kleinbuchstaben-Hex.
enum FileSHA1Hasher {

    /// Streamt die Datei in 256-KB-Blöcken durch `Insecure.SHA1`.
    ///
    /// Prüft `streamStatus != .error` vor der Schleife und bricht bei negativem
    /// `read`-Rückgabewert ab, damit weder fehlende Dateien noch abgebrochene
    /// Lesevorgänge einen scheinbar gültigen Hash liefern.
    nonisolated static func sha1Hex(url: URL) -> String? {
        guard let inputStream = InputStream(url: url) else { return nil }
        inputStream.open()
        defer { inputStream.close() }

        guard inputStream.streamStatus != .error, inputStream.streamError == nil else {
            return nil
        }

        var hasher = Insecure.SHA1()
        let bufferSize = 256 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        while inputStream.hasBytesAvailable {
            let readBytes = inputStream.read(&buffer, maxLength: bufferSize)
            if readBytes < 0 { return nil }
            if readBytes == 0 { break }
            hasher.update(data: buffer[0..<readBytes])
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension ResumableUploadClient {
    init(
        apiClient: ImmichAPIClient,
        session: URLSession? = nil,
        chunkSize: Int = ResumableUploadClient.defaultChunkSize,
        maxResyncAttempts: Int = 3
    ) {
        self.init(
            baseURL: apiClient.baseURL,
            apiKey: apiClient.apiKey,
            sessionToken: apiClient.sessionToken,
            session: session ?? apiClient.uploadSession,
            chunkSize: chunkSize,
            maxResyncAttempts: maxResyncAttempts
        )
    }
}

extension ImmichAPIClient {

    /// Lädt eine lokale Datei hoch — ab `resumableThresholdBytes` zuerst per
    /// Resumable Upload (RUFH, Immich v4.0.0) mit automatischem Fallback auf
    /// gestreamtes `multipart/form-data` (`POST /api/assets`).
    func uploadAsset(
        fileURL: URL,
        fileName: String,
        fileCreatedAt: Date,
        fileModifiedAt: Date,
        isFavorite: Bool = false,
        livePhotoVideoId: String? = nil,
        checksumHex: String? = nil,
        iCloudId: String? = nil,
        resumableThresholdBytes: Int64 = ResumableUploadClient.defaultThresholdBytes
    ) async throws -> ImmichUploadResult {
        let fileSize = (try? ResumableUploadClient.fileSize(at: fileURL)) ?? 0
        if fileSize >= resumableThresholdBytes, !ResumableUploadClient.isKnownUnsupported(baseURL: baseURL) {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let resumable = ResumableUploadClient(apiClient: self)
            do {
                let decoded = try await resumable.uploadFile(
                    fileURL: fileURL,
                    fileName: fileName,
                    fileCreatedAt: formatter.string(from: fileCreatedAt),
                    fileModifiedAt: formatter.string(from: fileModifiedAt),
                    isFavorite: isFavorite,
                    livePhotoVideoId: livePhotoVideoId,
                    iCloudId: iCloudId
                )
                let normalizedStatus = decoded.status?.lowercased() ?? ""
                let isDuplicate = normalizedStatus.contains("duplicate") || normalizedStatus.contains("exists")
                return ImmichUploadResult(id: decoded.id, isDuplicate: isDuplicate, status: decoded.status)
            } catch ResumableUploadError.unsupportedByServer {
                // Nahtloser Fallback auf klassisches POST /api/assets
            } catch ResumableUploadError.httpError(401, _) {
                throw APIError.apiKeyRejected
            } catch ResumableUploadError.httpError(403, _) {
                throw APIError.apiKeyLacksPermission("asset.upload")
            } catch ResumableUploadError.httpError(let code, _) {
                throw APIError.httpError(code)
            }
        }

        let url = baseURL.appending(path: "api/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyAuthHeaders(to: &request)

        let boundary = UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let checksumHex, !checksumHex.isEmpty {
            request.setValue(checksumHex, forHTTPHeaderField: "x-immich-checksum")
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: "pocket-upload-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try Self.writeMultipartUploadBody(
            to: tempURL,
            fileURL: fileURL,
            fileName: fileName,
            boundary: boundary,
            fileCreatedAt: fileCreatedAt,
            fileModifiedAt: fileModifiedAt,
            isFavorite: isFavorite,
            livePhotoVideoId: livePhotoVideoId
        )

        let (data, response) = try await performUpload(for: request, fromFile: tempURL)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.invalidResponse
        }
        guard (200...201).contains(http.statusCode) else {
            if http.statusCode == 401 {
                throw APIError.apiKeyRejected
            }
            if http.statusCode == 403 {
                throw APIError.apiKeyLacksPermission("asset.upload")
            }
            throw APIError.httpError(http.statusCode)
        }

        let decoded = try JSONDecoder().decode(UploadResponse.self, from: data)
        let normalizedStatus = decoded.status?.lowercased() ?? ""
        let isDuplicate = normalizedStatus.contains("duplicate") || normalizedStatus.contains("exists")
        return ImmichUploadResult(id: decoded.id, isDuplicate: isDuplicate, status: decoded.status)
    }

    private static func writeMultipartUploadBody(
        to destinationURL: URL,
        fileURL: URL,
        fileName: String,
        boundary: String,
        fileCreatedAt: Date,
        fileModifiedAt: Date,
        isFavorite: Bool,
        livePhotoVideoId: String?
    ) throws {
        guard let outputStream = OutputStream(url: destinationURL, append: false) else {
            throw APIError.operationFailed("Could not open temporary upload stream.")
        }
        outputStream.open()
        defer { outputStream.close() }

        func writeData(_ data: Data) throws {
            var remaining = data.count
            var offset = 0
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                while remaining > 0 {
                    let written = outputStream.write(base.advanced(by: offset), maxLength: remaining)
                    if written <= 0 {
                        throw outputStream.streamError ?? APIError.operationFailed("Upload stream write failed.")
                    }
                    offset += written
                    remaining -= written
                }
            }
        }

        func writeString(_ string: String) throws {
            try writeData(Data(string.utf8))
        }

        func writeField(name: String, value: String) throws {
            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try writeString("\(value)\r\n")
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        try writeField(name: "fileCreatedAt", value: formatter.string(from: fileCreatedAt))
        try writeField(name: "fileModifiedAt", value: formatter.string(from: fileModifiedAt))
        try writeField(name: "isFavorite", value: isFavorite ? "true" : "false")
        if let livePhotoVideoId, !livePhotoVideoId.isEmpty {
            try writeField(name: "livePhotoVideoId", value: livePhotoVideoId)
        }

        let escapedFileName = fileName.replacingOccurrences(of: "\"", with: "_")
        let mimeType = MIMEType.mimeType(for: URL(fileURLWithPath: fileName))
        try writeString("--\(boundary)\r\n")
        try writeString("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(escapedFileName)\"\r\n")
        try writeString("Content-Type: \(mimeType)\r\n\r\n")

        guard let inputStream = InputStream(url: fileURL) else {
            throw APIError.operationFailed("Could not read file for upload.")
        }
        inputStream.open()
        defer { inputStream.close() }

        guard inputStream.streamStatus != .error, inputStream.streamError == nil else {
            throw inputStream.streamError ?? APIError.operationFailed("Could not open source file for upload.")
        }

        let bufferSize = 256 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while inputStream.hasBytesAvailable {
            let readBytes = inputStream.read(&buffer, maxLength: bufferSize)
            if readBytes < 0 {
                throw inputStream.streamError ?? APIError.operationFailed("Failed to read file during upload.")
            }
            if readBytes == 0 { break }
            try writeData(Data(bytes: buffer, count: readBytes))
        }

        try writeString("\r\n--\(boundary)--\r\n")
    }
}
