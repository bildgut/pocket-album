import Foundation
import UniformTypeIdentifiers

/// Fehler bei Zeitüberschreitung eines PhotoKit-Löschschubs.
struct BatchTimeoutError: Error, Equatable, Sendable {}

private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<T, Error>?
    private var pendingResult: Result<T, Error>?

    func attach(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result = pendingResult {
            pendingResult = nil
            finished = true
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    @discardableResult
    func complete(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            return false
        }
        finished = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pendingResult = result
            lock.unlock()
        }
        return true
    }
}

/// Trennt 48-MP-ProRAW-Assets von Standard-Assets und kapselt einen
/// nicht-blockierenden Timeout-Schutz für `PHPhotoLibrary.performChanges`.
///
/// Hintergrund: Große ProRAW-DNG-Löschungen können PhotoKit XPC-seitig hängen
/// lassen. Durch die Aufteilung bleibt der reguläre Batch unbeeinträchtigt und
/// ein ProRAW-Hänger wird nach 90 Sekunden sauber abgebrochen.
enum ApplePhotoDeletionBatchSplitter {

    /// Mindestauflösung (36 MP) für die Heuristik hochauflösender ProRAW-DNGs.
    static let proRawMinPixelCount: Int64 = 36_000_000

    /// Trennt eine geordnete Liste von Kandidaten in Standard- und ProRAW-IDs
    /// unter Beibehaltung der jeweiligen Reihenfolge.
    static func splitProRaw(items: [(id: String, isProRaw: Bool)]) -> (standard: [String], proRaw: [String]) {
        var standard: [String] = []
        var proRaw: [String] = []
        for item in items {
            if item.isProRaw {
                proRaw.append(item.id)
            } else {
                standard.append(item.id)
            }
        }
        return (standard, proRaw)
    }

    /// Erkennt Apple ProRAW anhand von UTI, Dateiname und Pixelauflösung.
    ///
    /// Greift bei expliziten ProRAW-Markern/UTIs oder bei RAW/DNG-Assets ab
    /// `36_000_000` Pixeln (z. B. 48-MP-ProRAW-Aufnahmen).
    static func isProRawAsset(
        resourceTypes: [Int],
        utis: [String],
        fileNames: [String],
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Bool {
        // Ignoriere reine Nicht-Bild-Ressourcen nur dann, wenn Resource-Typen
        // angegeben sind und ausschließlich Video/Audio enthalten.
        let imageResourceTypes: Set<Int> = [1, 4, 5, 8] // photo, alternatePhoto, fullSizePhoto, adjustmentBasePhoto
        if !resourceTypes.isEmpty && !resourceTypes.contains(where: { imageResourceTypes.contains($0) }) {
            return false
        }

        let hasExplicitProRawMarker = utis.contains { uti in
            let lower = uti.lowercased()
            return lower.contains("pro-raw") || lower.contains("proraw")
        } || fileNames.contains { name in
            let lower = name.lowercased()
            return lower.contains("pro-raw") || lower.contains("proraw")
        }

        if hasExplicitProRawMarker {
            return true
        }

        let pixelCount = Int64(max(0, pixelWidth)) * Int64(max(0, pixelHeight))
        guard pixelCount >= proRawMinPixelCount else {
            return false
        }

        let hasRawUti = utis.contains { uti in
            let lower = uti.lowercased()
            if lower == "com.adobe.raw-image" || lower == "public.camera-raw-image" {
                return true
            }
            return UTType(uti)?.conforms(to: .rawImage) == true
        }
        let hasDngFilename = fileNames.contains { name in
            (name as NSString).pathExtension.lowercased() == "dng"
        }

        return hasRawUti || hasDngFilename
    }

    /// Führt `operation` mit hartem Timeout aus. Anders als `withThrowingTaskGroup`
    /// wartet dieser Wrapper bei Zeitüberschreitung nicht darauf, dass eine
    /// blockierte XPC-/PhotoKit-Operation kooperative Cancellation beachtet.
    static func runWithTimeout<T: Sendable>(
        timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate<T>()
        let workTask = Task {
            do {
                let value = try await operation()
                gate.complete(.success(value))
            } catch {
                gate.complete(.failure(error))
            }
        }
        let timeoutTask = Task {
            try await Task.sleep(for: timeout)
            if gate.complete(.failure(BatchTimeoutError())) {
                workTask.cancel()
            }
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.attach(continuation)
            }
        } onCancel: {
            workTask.cancel()
            timeoutTask.cancel()
            gate.complete(.failure(CancellationError()))
        }
    }
}
