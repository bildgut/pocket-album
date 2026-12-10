import AVFoundation
import CoreGraphics
import Foundation
import os

/// Cached Live Photo motion clips and key-photo matching for both macOS and iOS viewers.
///
/// Downloads the original motion clip once into `Caches/LiveMotions`, keeping the 40 most
/// recently used files. Extracts Apple's `mdta/com.apple.quicktime.still-image-time` marker
/// (ignoring markers at the very start `<= 0.02 s`, as trimmed movies leave one there) and
/// falls back to 48-px grayscale frame matching against the encoded whole frame for Google
/// Motion Photos that carry no marker.
actor LiveMotions {
    static let shared = LiveMotions()

    struct Motion: Sendable, Equatable {
        let file: URL
        /// The key photo's moment in the motion, where the movie marks it.
        let keyPhoto: CMTime?
    }

    /// Photos' glimpse timing: 0.6 s of motion up to the key photo, with the last 0.17 s eased
    /// to 0.7x speed, then a 0.25 s fade into the still photo; full playback settles in 0.3 s.
    enum Timing {
        static let glimpseLead: Double = 0.6
        static let glimpseEase: Double = 0.17
        static let glimpseEaseRate: Float = 0.7
        static let glimpseSettle: Double = 0.25
        static let settle: Double = 0.3
    }

    /// The key photo's moment in a motion of `duration`: `found` if strictly within
    /// `(0, duration)`, else the midpoint.
    nonisolated static func keyPhoto(_ found: CMTime?, duration: CMTime) -> CMTime {
        if let found, found.isNumeric, duration.isNumeric, found.seconds > 0, found < duration {
            return found
        }
        let midpoint = duration.isNumeric && duration.seconds.isFinite && duration.seconds > 0
            ? duration.seconds / 2
            : 0
        return CMTime(seconds: midpoint, preferredTimescale: 600)
    }

    /// Where a glimpse starts: `Timing.glimpseLead` before the key photo, clamped to zero.
    nonisolated static func glimpseStart(_ found: CMTime?, duration: CMTime) -> CMTime {
        let key = keyPhoto(found, duration: duration).seconds
        return CMTime(seconds: max(0, key - Timing.glimpseLead), preferredTimescale: 600)
    }

    private static let defaultKept = 40
    private static let stillImageTimeIdentifier = "mdta/com.apple.quicktime.still-image-time"

    private let folder: URL
    private let session: URLSession
    private let ownsSession: Bool
    private let keptCount: Int

    private var loading: [String: Task<Motion, any Error>] = [:]
    /// Cached key photo times discovered by grayscale matching, keyed by motion file URL.
    private var matched: [URL: CMTime] = [:]

    init(
        folder: URL? = nil,
        session: URLSession? = nil,
        keptCount: Int = LiveMotions.defaultKept
    ) {
        self.folder = folder ?? Self.defaultCacheFolder()
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = URLSession.mitSichererWeiterleitung(.default)
            self.ownsSession = true
        }
        self.keptCount = max(1, keptCount)
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    private static func defaultCacheFolder() -> URL {
        if AppEnvironment.isRunningTests {
            return AppEnvironment.supportDirectory.appendingPathComponent("LiveMotions", isDirectory: true)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("LiveMotions", isDirectory: true)
    }

    /// Convenience overload building an authenticated original request from `ImmichAPIClient`.
    func motion(_ videoID: String, apiClient: ImmichAPIClient) async throws -> Motion {
        var request = URLRequest(url: apiClient.originalURL(assetId: videoID))
        request.setValue(apiClient.apiKey, forHTTPHeaderField: "x-api-key")
        return try await motion(videoID, request: request)
    }

    /// Returns the motion for `videoID` from the LRU cache or downloads it via `request`.
    /// Concurrent callers asking for the same `videoID` share a single in-flight download.
    func motion(_ videoID: String, request: URLRequest) async throws -> Motion {
        if let task = loading[videoID] {
            return try await task.value
        }
        let task = Task { try await load(videoID, request: request) }
        loading[videoID] = task
        do {
            let result = try await task.value
            loading[videoID] = nil
            return result
        } catch {
            loading[videoID] = nil
            throw error
        }
    }

    private func load(_ videoID: String, request: URLRequest) async throws -> Motion {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let safeID = Self.safeIdentifier(videoID)
        let file = folder.appendingPathComponent(safeID + ".mov")

        if manager.fileExists(atPath: file.path) {
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        } else {
            let (downloaded, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? manager.removeItem(at: downloaded)
                throw URLError(.badServerResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                try? manager.removeItem(at: downloaded)
                throw APIError.httpError(http.statusCode)
            }
            try Task.checkCancellation()
            try? manager.removeItem(at: file)
            try manager.moveItem(at: downloaded, to: file)
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            trim()
        }

        return await Self.marks(in: file)
    }

    /// Reads `mdta/com.apple.quicktime.still-image-time` via `AVAssetReaderOutputMetadataAdaptor`.
    /// Markers at `<= 0.02 s` are ignored because trimmed movies keep a stale marker at t=0.
    nonisolated static func marks(in file: URL) async -> Motion {
        let asset = AVURLAsset(url: file)
        var keyPhoto: CMTime?

        let tracks = (try? await asset.loadTracks(withMediaType: .metadata)) ?? []
        for track in tracks {
            let formats = (try? await track.load(.formatDescriptions)) ?? []
            let identifiers = formats.flatMap {
                (CMMetadataFormatDescriptionGetIdentifiers($0) as? [String]) ?? []
            }
            guard identifiers.contains(stillImageTimeIdentifier),
                  let reader = try? AVAssetReader(asset: asset) else { continue }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
            reader.add(output)
            guard reader.startReading() else { continue }

            while let group = adaptor.nextTimedMetadataGroup() {
                if group.items.contains(where: { $0.identifier?.rawValue == stillImageTimeIdentifier }),
                   group.timeRange.start.seconds > 0.02 {
                    keyPhoto = group.timeRange.start
                }
            }
        }

        return Motion(file: file, keyPhoto: keyPhoto)
    }

    /// Finds the frame in `motion` whose whole encoded frame matches `photo` most closely
    /// (compared on a 48-px wide grayscale grid), used when no metadata marker is present.
    func keyPhoto(matching photo: CGImage, in motion: Motion) async -> CMTime? {
        if let cached = matched[motion.file] { return cached }
        guard photo.width > 0, photo.height > 0 else { return nil }

        let asset = AVURLAsset(url: motion.file)
        guard let duration = try? await asset.load(.duration),
              duration.isNumeric, duration.seconds > 0 else { return nil }

        let width = 48
        let height = max(1, Int((48.0 * Double(photo.height) / Double(photo.width)).rounded()))
        let target = Self.grayscale(photo, width: width, height: height)
        guard !target.isEmpty else { return nil }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.apertureMode = .encodedPixels
        generator.maximumSize = CGSize(width: width * 2, height: height * 2)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var best: (time: CMTime, difference: Float)?
        var seconds = 0.0
        while seconds < duration.seconds {
            if Task.isCancelled { return nil }
            let requested = CMTime(seconds: seconds, preferredTimescale: 600)
            if let (image, actual) = try? await generator.image(at: requested) {
                let frame = Self.grayscale(image, width: width, height: height)
                if frame.count == target.count {
                    var total: Float = 0
                    for index in 0..<frame.count {
                        total += abs(frame[index] - target[index])
                    }
                    if best == nil || total < best!.difference {
                        best = (actual, total)
                    }
                }
            }
            seconds += 1.0 / 30.0
        }

        if let time = best?.time {
            matched[motion.file] = time
        }
        return best?.time
    }

    /// Samples an image into a small grayscale buffer for frame similarity comparison.
    nonisolated static func grayscale(_ image: CGImage, width: Int, height: Int) -> [Float] {
        guard width > 0, height > 0 else { return [] }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return [] }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<(width * height)).map { index in
            let offset = index * 4
            return (Float(pixels[offset]) + 2.0 * Float(pixels[offset + 1]) + Float(pixels[offset + 2])) / 4.0
        }
    }

    /// Clears all in-flight loads, matched key photos, and cached motion files on sign-out.
    func removeAll() {
        for task in loading.values {
            task.cancel()
        }
        loading = [:]
        matched = [:]
        try? FileManager.default.removeItem(at: folder)
    }

    /// Keeps only the `keptCount` (default 40) most recently modified motion files.
    private func trim() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let byRecency = files.sorted { lhs, rhs in
            let first = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let second = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            return first > second
        }

        for obsolete in byRecency.dropFirst(keptCount) {
            matched.removeValue(forKey: obsolete)
            try? manager.removeItem(at: obsolete)
        }
    }

    private static func safeIdentifier(_ raw: String) -> String {
        let last = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if last.isEmpty || last == "." || last == ".." || last == "/" {
            return UUID().uuidString
        }
        return last
    }
}
