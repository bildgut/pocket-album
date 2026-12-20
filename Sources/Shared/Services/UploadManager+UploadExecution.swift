import Foundation

extension UploadManager {
    // MARK: - Retry

    /// Retry all failed items (optionally filtered to one session).
    func retryFailed(sessionId: UUID? = nil) {
        for i in items.indices {
            guard case .failed = items[i].state else { continue }
            if let sid = sessionId, items[i].sessionId != sid { continue }
            items[i].state = .pending
            items[i].retryCount = 0
            // Update persisted retry count
            updatePersistedRetryCount(for: items[i])
        }
        processQueue()
    }

    /// Ob ein Eintrag fertig ist — gleich mit welchem Ausgang.
    ///
    /// Eine Stelle statt zwei: In `clearCompleted` stand diese Aufzählung wörtlich
    /// zweimal, einmal für `removePersistedItems` und einmal für das Entfernen aus
    /// `items`. Liefen die beiden auseinander — etwa weil ein fünfter Endzustand nur in
    /// einer der Listen landet —, bliebe ein gespeicherter Eintrag ohne Zeile in der
    /// Oberfläche zurück oder umgekehrt: Er wäre weder sichtbar noch löschbar.
    ///
    /// Bewusst **nicht** dieselbe Menge wie `completedCount`: Die zählt `failed` nicht
    /// mit, weil sie den Fortschritt misst. Hier geht es darum, ob noch etwas passiert.
    nonisolated static func isFinished(_ item: UploadItem) -> Bool {
        switch item.state {
        case .complete, .duplicate, .failed, .checksumMismatch: return true
        case .pending, .uploading, .retrying:                   return false
        }
    }

    /// Clear completed/failed items from the list
    func clearCompleted() {
        removePersistedItems(items.filter(Self.isFinished))
        items.removeAll(where: Self.isFinished)
        pruneEmptySessions()
    }

    func clearAll() {
        for task in uploadTasks.values {
            task.cancel()
        }
        uploadTasks.removeAll()
        let pendingHandlers = completionHandlers
        completionHandlers.removeAll()
        for handler in pendingHandlers.values {
            handler(.failure(CancellationError()))
        }
        removePersistedItems(items)
        items.removeAll()
        sessions.removeAll()
    }

    // MARK: - Upload Logic

    enum UploadMultipartError: LocalizedError, Sendable {
        case cannotOpenOutputStream
        case cannotOpenInputStream
        case streamOpenFailed(String)
        case readFailed
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .cannotOpenOutputStream:
                return "Temporäre Upload-Datei konnte nicht zum Schreiben geöffnet werden."
            case .cannotOpenInputStream:
                return "Quelldatei konnte nicht zum Lesen geöffnet werden."
            case .streamOpenFailed(let detail):
                return "Stream-Fehler beim Erstellen des Uploads: \(detail)"
            case .readFailed:
                return "Lesefehler beim Streamen der Quelldatei."
            case .writeFailed:
                return "Schreibfehler beim Erstellen der temporären Upload-Datei."
            }
        }
    }

    /// Erstellt die temporäre Multipart-Datei vollständig außerhalb des `@MainActor`,
    /// ohne Force-Unwraps und mit lückenloser Schreib-/Lese-Fehlerprüfung.
    nonisolated static func buildMultipartFile(
        fileURL: URL,
        fileName: String,
        mimeType: String,
        boundary: String,
        createdAt: Date,
        modifiedAt: Date,
        livePhotoVideoId: String?
    ) throws -> URL {
        let formatter = ISO8601DateFormatter()
        let tempURL = FileManager.default.temporaryDirectory
            .appending(path: "upload-\(UUID().uuidString).multipart")

        do {
            guard let outputStream = OutputStream(url: tempURL, append: false) else {
                throw UploadMultipartError.cannotOpenOutputStream
            }
            outputStream.open()
            defer { outputStream.close() }

            if outputStream.streamStatus == .error || outputStream.streamError != nil {
                throw outputStream.streamError ?? UploadMultipartError.streamOpenFailed("OutputStream")
            }

            func writeAll(_ buffer: UnsafePointer<UInt8>, count: Int) throws {
                var writtenTotal = 0
                while writtenTotal < count {
                    let written = outputStream.write(
                        buffer.advanced(by: writtenTotal),
                        maxLength: count - writtenTotal
                    )
                    if written <= 0 {
                        throw outputStream.streamError ?? UploadMultipartError.writeFailed
                    }
                    writtenTotal += written
                }
            }

            func writeString(_ s: String) throws {
                let data = Data(s.utf8)
                guard !data.isEmpty else { return }
                try data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    try writeAll(base, count: data.count)
                }
            }

            try writeString("--\(boundary)\r\nContent-Disposition: form-data; name=\"fileCreatedAt\"\r\n\r\n\(formatter.string(from: createdAt))\r\n")
            try writeString("--\(boundary)\r\nContent-Disposition: form-data; name=\"fileModifiedAt\"\r\n\r\n\(formatter.string(from: modifiedAt))\r\n")

            if let liveVideoId = livePhotoVideoId {
                try writeString("--\(boundary)\r\nContent-Disposition: form-data; name=\"livePhotoVideoId\"\r\n\r\n\(liveVideoId)\r\n")
            }

            try writeString("--\(boundary)\r\nContent-Disposition: form-data; name=\"assetData\"; filename=\"\(fileName)\"\r\nContent-Type: \(mimeType)\r\n\r\n")

            guard let inputStream = InputStream(url: fileURL) else {
                throw UploadMultipartError.cannotOpenInputStream
            }
            inputStream.open()
            defer { inputStream.close() }

            if inputStream.streamStatus == .error || inputStream.streamError != nil {
                throw inputStream.streamError ?? UploadMultipartError.streamOpenFailed("InputStream")
            }

            let bufferSize = 256 * 1024
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            while inputStream.hasBytesAvailable {
                try Task.checkCancellation()
                let read = inputStream.read(&buffer, maxLength: bufferSize)
                if read < 0 {
                    throw inputStream.streamError ?? UploadMultipartError.readFailed
                }
                if read == 0 {
                    break
                }
                try buffer.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return }
                    try writeAll(base, count: read)
                }
            }

            try writeString("\r\n--\(boundary)--\r\n")
            if outputStream.streamStatus == .error || outputStream.streamError != nil {
                throw outputStream.streamError ?? UploadMultipartError.writeFailed
            }
            return tempURL
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    func performUpload(_ item: UploadItem) async throws -> UploadResult {
        let fileURL = item.fileURL
        let fileName = item.fileName
        let livePhotoVideoId = item.livePhotoVideoId
        let exactCreationDate = await EXIFExtractor.extractCreationDate(from: fileURL)

        let fileAttrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0
        let createdAt = exactCreationDate ?? fileAttrs?[.creationDate] as? Date ?? Date()
        let modifiedAt = fileAttrs?[.modificationDate] as? Date ?? Date()

        // Ab 16 MiB zuerst Resumable Upload (RUFH, Immich v4.0.0) versuchen;
        // bei 404/405/501 nahtlos auf klassisches Multipart zurückfallen.
        if fileSize >= ResumableUploadClient.defaultThresholdBytes {
            let formatter = ISO8601DateFormatter()
            let itemId = item.id
            let resumableClient = ResumableUploadClient(apiClient: apiClient, session: uploadSession)
            do {
                let result = try await resumableClient.uploadFile(
                    fileURL: fileURL,
                    fileName: fileName,
                    fileCreatedAt: formatter.string(from: createdAt),
                    fileModifiedAt: formatter.string(from: modifiedAt),
                    livePhotoVideoId: livePhotoVideoId,
                    onProgress: { [weak self] sent, total in
                        guard total > 0 else { return }
                        let fraction = Double(sent) / Double(total)
                        Task { @MainActor [weak self] in
                            guard let self,
                                  let idx = self.items.firstIndex(where: { $0.id == itemId }) else { return }
                            self.items[idx].progress = fraction
                        }
                    }
                )
                let statusValue = result.status?.lowercased() ?? ""
                let isDuplicate = statusValue.contains("duplicate") || statusValue.contains("exists")
                return UploadResult(id: result.id, isDuplicate: isDuplicate)
            } catch ResumableUploadError.unsupportedByServer {
                // Fallback auf POST /api/assets
            }
        }

        let url = apiClient.baseURL.appending(path: "api/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        apiClient.applyAuthHeaders(to: &request)

        let boundary = UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let mimeType = mimeTypeFor(fileURL)
        let tempURL = try await Task.detached(priority: .utility) {
            return try Self.buildMultipartFile(
                fileURL: fileURL,
                fileName: fileName,
                mimeType: mimeType,
                boundary: boundary,
                createdAt: createdAt,
                modifiedAt: modifiedAt,
                livePhotoVideoId: livePhotoVideoId
            )
        }.value
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Upload from temp file (streamed via apiClient.sessionConfiguration + SichereWeiterleitung)
        let (data, response) = try await uploadSession.upload(for: request, fromFile: tempURL)
        guard let http = response as? HTTPURLResponse, (200...201).contains(http.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw APIError.httpError(statusCode)
        }

        let result = try JSONDecoder().decode(UploadResponse.self, from: data)
        let statusValue = result.status?.lowercased() ?? ""
        let isDuplicate = statusValue.contains("duplicate") || statusValue.contains("exists")
        return UploadResult(id: result.id, isDuplicate: isDuplicate)
    }

    private func mimeTypeFor(_ url: URL) -> String {
        MIMEType.mimeType(for: url)
    }
}

struct UploadResult {
    let id: String
    let isDuplicate: Bool
}
