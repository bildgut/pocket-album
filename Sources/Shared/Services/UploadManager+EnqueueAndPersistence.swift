import Foundation
import SwiftData

extension UploadManager {
    // MARK: - Restore on launch

    /// Reload any previously persisted pending/failed uploads and re-enqueue them.
    /// Call once after `modelContext` is set (e.g. from `.onAppear`).
    func restorePendingUploads() {
        guard let ctx = modelContext else { return }
        let entries = (try? ctx.fetch(FetchDescriptor<UploadQueueEntry>())) ?? []
        guard !entries.isEmpty else { return }

        AppLogger.upload.info("UploadManager: restoring \(entries.count) persisted upload(s) from queue")

        // Group entries by session so we can restore session labels
        var seenSessions: [String: UploadSession] = [:]
        for entry in entries {
            let sessionUUID = UUID(uuidString: entry.sessionId) ?? UUID()
            if seenSessions[entry.sessionId] == nil {
                seenSessions[entry.sessionId] = UploadSession(
                    id: sessionUUID,
                    label: entry.sessionLabel,
                    createdAt: entry.createdAt
                )
            }
        }
        for session in seenSessions.values {
            if !sessions.contains(where: { $0.id == session.id }) {
                sessions.append(session)
            }
        }

        let restoredItems = entries.map { entry in
            UploadItem(
                id: UUID(uuidString: entry.entryId) ?? UUID(),
                fileURL: entry.fileURL,
                fileName: entry.fileName,
                albumId: entry.albumId,
                sourceLocalIdentifier: nil,
                livePhotoVideoId: nil,
                sessionId: UUID(uuidString: entry.sessionId) ?? UUID(),
                isPersisted: true,
                retryCount: entry.retryCount
            )
        }
        items.append(contentsOf: restoredItems)
        processQueue()
    }

    // MARK: - Enqueue (file-based)

    /// Enqueue files for upload (optionally to specific album).
    /// A new session is created for this batch and all items are persisted to SwiftData.
    @discardableResult
    func enqueue(urls: [URL], albumId: String? = nil, sessionLabel: String? = nil) -> UploadSession {
        let session = UploadSession(
            label: sessionLabel ?? (urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) Dateien")
        )
        sessions.append(session)

        let newItems = urls.map { url in
            UploadItem(
                fileURL: url,
                fileName: url.lastPathComponent,
                albumId: albumId,
                sourceLocalIdentifier: nil,
                livePhotoVideoId: nil,
                sessionId: session.id,
                isPersisted: true
            )
        }
        items.append(contentsOf: newItems)
        persistItems(newItems, session: session)
        processQueue()
        return session
    }

    /// Enqueue a single Apple Photos export and receive upload completion.
    /// Apple Photos temp-exports are NOT persisted (files are ephemeral temp paths).
    func enqueueApplePhoto(
        url: URL,
        localIdentifier: String,
        livePhotoVideoId: String? = nil,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let item = UploadItem(
            fileURL: url,
            fileName: url.lastPathComponent,
            albumId: nil,
            sourceLocalIdentifier: localIdentifier,
            livePhotoVideoId: livePhotoVideoId,
            sessionId: UUID(),
            isPersisted: false
        )
        completionHandlers[item.id] = completion
        items.append(item)
        processQueue()
    }

    // MARK: - Persistence Helpers

    private func persistItems(_ items: [UploadItem], session: UploadSession) {
        guard let ctx = modelContext else { return }
        for item in items where item.isPersisted {
            let entry = UploadQueueEntry(
                entryId: item.id,
                fileURL: item.fileURL,
                fileName: item.fileName,
                albumId: item.albumId,
                sessionId: session.id,
                sessionLabel: session.label,
                retryCount: item.retryCount
            )
            ctx.insert(entry)
        }
        try? ctx.save()
    }

    func removePersistedItem(id: UUID) {
        guard let ctx = modelContext else { return }
        let idStr = id.uuidString
        let descriptor = FetchDescriptor<UploadQueueEntry>(
            predicate: #Predicate { $0.entryId == idStr }
        )
        if let entry = try? ctx.fetch(descriptor).first {
            ctx.delete(entry)
            try? ctx.save()
        }
    }

    func removePersistedItems(_ items: [UploadItem]) {
        guard let ctx = modelContext, !items.isEmpty else { return }
        let ids = Set(items.map(\.id.uuidString))
        let descriptor = FetchDescriptor<UploadQueueEntry>()
        let entries = (try? ctx.fetch(descriptor)) ?? []
        for entry in entries where ids.contains(entry.entryId) {
            ctx.delete(entry)
        }
        try? ctx.save()
    }

    func updatePersistedRetryCount(for item: UploadItem) {
        guard let ctx = modelContext, item.isPersisted else { return }
        let idStr = item.id.uuidString
        let descriptor = FetchDescriptor<UploadQueueEntry>(
            predicate: #Predicate { $0.entryId == idStr }
        )
        if let entry = try? ctx.fetch(descriptor).first {
            entry.retryCount = item.retryCount
            try? ctx.save()
        }
    }

    func pruneEmptySessions() {
        let activeSessions = Set(items.map(\.sessionId))
        sessions.removeAll { !activeSessions.contains($0.id) }
    }
}
