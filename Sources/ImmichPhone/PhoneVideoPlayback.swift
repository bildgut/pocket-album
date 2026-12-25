import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import MediaPlayer
import UIKit

/// 8-Video-LRU-Cache für Video-Keyframes (`PhoneVideoBar`).
struct PhoneVideoKeyframeCache {
    static let defaultCapacity = 8

    let capacity: Int
    private var storage: [String: [CGImage]] = [:]
    /// Ältester Eintrag vorn, zuletzt genutzter Eintrag hinten.
    private var order: [String] = []

    init(capacity: Int = PhoneVideoKeyframeCache.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    var count: Int { order.count }
    var keysMostRecentLast: [String] { order }

    mutating func frames(for itemID: String) -> [CGImage]? {
        guard let frames = storage[itemID] else { return nil }
        touch(itemID)
        return frames
    }

    mutating func store(_ frames: [CGImage], for itemID: String) {
        storage[itemID] = frames
        touch(itemID)
        while order.count > capacity {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
    }

    private mutating func touch(_ itemID: String) {
        order.removeAll { $0 == itemID }
        order.append(itemID)
    }
}

/// Quelle eines Videos für `PhoneVideoPlayer`: lokal (`file://`, ohne HTTP-Header) oder
/// Server-Stream (`immich-stream://` über `VideoStream` mit `apiClient.authHeaders`).
enum PhoneVideoStreamSource: Equatable {
    case local(URL)
    case remote(url: URL, headers: [String: String])

    /// Wählt die Videoquelle:
    /// 1. Lokale Offline-Datei (`file://`) gewinnt immer, solange `localFailed == false`.
    /// 2. Sonst Server-Stream über `playbackURL` + `apiClient.authHeaders` (API-Key oder Bearer).
    static func resolve(
        assetId: String,
        localFile: URL?,
        localFailed: Bool,
        apiClient: ImmichAPIClient?
    ) -> PhoneVideoStreamSource? {
        let effectiveLocal = localFailed ? nil : localFile
        if let apiClient {
            let mediaSource = PhoneMediaSource.waehle(
                lokaleDatei: effectiveLocal,
                fernURL: apiClient.playbackURL(assetId: assetId),
                apiKey: apiClient.apiKey
            )
            switch mediaSource {
            case .lokal(let url):
                return .local(url)
            case .server(let url, _):
                return .remote(url: url, headers: apiClient.authHeaders)
            }
        }
        if let effectiveLocal, effectiveLocal.isFileURL {
            return .local(effectiveLocal)
        }
        return nil
    }

    /// Erzeugt das passende `AVURLAsset`: lokal direkt als `file://`, remote über `VideoStream` (`immich-stream://`).
    func makeAsset(streamSession: StreamSession = .shared) -> AVURLAsset {
        switch self {
        case .local(let url):
            return AVURLAsset(url: url)
        case .remote(let url, let headers):
            return VideoStream.asset(url: url, headers: headers, streamSession: streamSession)
        }
    }

    var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    var logName: String {
        isLocal ? "Platte" : "Server"
    }
}

/// Steuert den aktuell aktiven `AVPlayer` eines Videos im iOS-Viewer:
/// - Transportzustand (`isPlaying`, `elapsed`, `duration`, `isMuted`, `scrubbing`)
/// - 10 Keyframes via `AVAssetImageGenerator`, gecached in einem 8-Video-LRU-Cache
/// - `MPNowPlayingSession` + `AVPlayerItem.nowPlayingInfo` (Titel/Datum/Dauer/Poster, Remote-Commands)
/// - Sicheres `nowPlayingSession.removePlayer(player)` vor dem Freigeben
@MainActor
@Observable
final class PhoneVideoPlayback {
    nonisolated static let frameCount = 10

    private(set) var itemID: String?
    private(set) var isPlaying = false
    private(set) var elapsed: Double = 0
    private(set) var duration: Double = 0
    private(set) var isMuted = false
    private(set) var scrubbing: Double?
    private(set) var frames: [CGImage] = []

    var isScrubbing: Bool { scrubbing != nil }

    /// Wird gerufen, wenn das Video regulär bis zum Ende gelaufen ist.
    @ObservationIgnored var ended: () -> Void = {}

    // MARK: - Diagnostics / Testable State

    private(set) var removedNowPlayingPlayersCount = 0
    private(set) var lastNowPlayingInfo: [String: Any]?
    var hasActiveNowPlayingSession: Bool { nowPlaying != nil }
    var cachedKeyframeItemIDs: [String] { keyframeCache.keysMostRecentLast }

    // MARK: - Private Resources

    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var resumeAfterScrub = false
    @ObservationIgnored private var framesTask: Task<Void, Never>?
    @ObservationIgnored private var keyframeCache = PhoneVideoKeyframeCache()
    @ObservationIgnored private var nowPlaying: MPNowPlayingSession?
    @ObservationIgnored private var remoteCommandTargets: [(command: MPRemoteCommand, target: Any)] = []
    @ObservationIgnored private var nowPlayingTitle: (itemID: String, title: String)?
    @ObservationIgnored private var nowPlayingDate: (itemID: String, dateText: String)?
    @ObservationIgnored private var nowPlayingPoster: (itemID: String, image: CGImage)?
    @ObservationIgnored private let customFrameExtractor: (@Sendable (AVAsset) async -> [CGImage])?

    init(
        cacheCapacity: Int = PhoneVideoKeyframeCache.defaultCapacity,
        frameExtractor: (@Sendable (AVAsset) async -> [CGImage])? = nil
    ) {
        self.keyframeCache = PhoneVideoKeyframeCache(capacity: cacheCapacity)
        self.customFrameExtractor = frameExtractor
    }

    /// Übergibt den aktiven `AVPlayer` an Leiste, Keyframe-Strip und `MPNowPlayingSession`.
    func attach(_ player: AVPlayer, itemID: String, enableNowPlaying: Bool = true) {
        guard self.player !== player else { return }
        release()
        self.player = player
        self.itemID = itemID
        isMuted = player.isMuted
        elapsed = player.currentTime().seconds.finiteOrZero
        duration = player.currentItem?.duration.seconds.finiteOrZero ?? 0
        isPlaying = player.timeControlStatus != .paused

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.timeChanged(time.seconds.finiteOrZero)
            }
        }

        if let cachedFrames = keyframeCache.frames(for: itemID) {
            frames = cachedFrames
        } else {
            frames = []
            if let asset = player.currentItem?.asset {
                readFrames(asset, itemID: itemID)
            }
        }

        // KVO-Wert immer direkt vom `observed`-Objekt lesen, niemals `change.newValue` (CLAUDE.md).
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observed, _ in
            let playing = observed.timeControlStatus != .paused
            Task { @MainActor [weak self] in
                self?.isPlaying = playing
            }
        })

        if let item = player.currentItem {
            observations.append(item.observe(\.duration, options: [.initial, .new]) { [weak self] observed, _ in
                let raw = observed.duration.seconds
                let seconds = raw.isFinite && raw >= 0 ? raw : 0
                Task { @MainActor [weak self] in
                    self?.duration = seconds
                    self?.describeForNowPlaying()
                }
            })

            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: item,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isPlaying = false
                    self?.ended()
                }
            }
        }

        describeForNowPlaying()
        if enableNowPlaying {
            startNowPlaying(player)
        }
    }

    /// Titel des Videos für `MPNowPlayingSession`.
    func nameForNowPlaying(_ title: String, itemID: String) {
        nowPlayingTitle = (itemID, title)
        describeForNowPlaying()
    }

    /// Aufnahmedatum / Untertitel des Videos für `MPNowPlayingSession`.
    func dateForNowPlaying(_ dateText: String, itemID: String) {
        nowPlayingDate = (itemID, dateText)
        describeForNowPlaying()
    }

    /// Vorschaubild als Artwork für `MPNowPlayingSession`.
    func pictureForNowPlaying(_ poster: CGImage, itemID: String) {
        nowPlayingPoster = (itemID, poster)
        describeForNowPlaying()
    }

    /// Löst einen einzelnen Player bei Seitenwechsel ab (falls dieser gerade aktiv war).
    func detach(itemID: String) {
        guard self.itemID == itemID else { return }
        release()
    }

    /// Beendet die aktive Wiedergabe-Bindung inkl. `MPNowPlayingSession`-Cleanup.
    func end() {
        release()
    }

    /// Speist Keyframes direkt in den LRU-Cache ein (z. B. für Tests).
    func cacheFrames(_ frames: [CGImage], for itemID: String) {
        keyframeCache.store(frames, for: itemID)
        if self.itemID == itemID {
            self.frames = frames
        }
    }

    // MARK: - Transport Controls

    func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus == .paused {
            if duration > 0, elapsed >= duration - 0.1 {
                player.seek(to: .zero)
                elapsed = 0
            }
            player.play()
        } else {
            player.pause()
        }
        isPlaying = player.timeControlStatus != .paused || player.rate != 0
    }

    func toggleMute() {
        guard let player else { return }
        player.isMuted.toggle()
        isMuted = player.isMuted
    }

    func beginScrub() {
        guard let player else { return }
        resumeAfterScrub = player.timeControlStatus != .paused
        player.pause()
        scrubbing = elapsed
    }

    func scrub(to seconds: Double) {
        guard let player else { return }
        let clamped = seconds.clamped(0, max(duration, 0))
        scrubbing = clamped
        let tolerance = CMTime(value: 1, timescale: 10)
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        )
    }

    func endScrub() {
        guard let player, let seconds = scrubbing else { return }
        let clamped = seconds.clamped(0, max(duration, 0))
        elapsed = clamped
        scrubbing = nil
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        if resumeAfterScrub {
            player.play()
        }
    }

    // MARK: - Now Playing

    private func describeForNowPlaying() {
        guard let itemID, let playerItem = player?.currentItem else { return }
        var info: [String: Any] = [:]
        if let named = nowPlayingTitle, named.itemID == itemID, !named.title.isEmpty {
            info[MPMediaItemPropertyTitle] = named.title
        }
        if let dated = nowPlayingDate, dated.itemID == itemID, !dated.dateText.isEmpty {
            info[MPMediaItemPropertyArtist] = dated.dateText
        }
        if duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let poster = nowPlayingPoster, poster.itemID == itemID {
            info[MPMediaItemPropertyArtwork] = Self.artwork(poster.image)
        }
        let resolved: [String: Any]? = info.isEmpty ? nil : info
        playerItem.nowPlayingInfo = resolved
        lastNowPlayingInfo = resolved
    }

    nonisolated private static func artwork(_ poster: CGImage) -> MPMediaItemArtwork {
        let picture = UIImage(cgImage: poster)
        return MPMediaItemArtwork(boundsSize: picture.size) { _ in picture }
    }

    private func startNowPlaying(_ player: AVPlayer) {
        let session = MPNowPlayingSession(players: [player])
        session.automaticallyPublishesNowPlayingInfo = true
        let commands = session.remoteCommandCenter

        remoteCommandTargets.append((
            commands.playCommand,
            commands.playCommand.addTarget(handler: Self.remoteCommand { [weak self] _ in
                if self?.player?.timeControlStatus == .paused {
                    self?.togglePlay()
                }
            })
        ))
        remoteCommandTargets.append((
            commands.pauseCommand,
            commands.pauseCommand.addTarget(handler: Self.remoteCommand { [weak self] _ in
                self?.player?.pause()
            })
        ))
        remoteCommandTargets.append((
            commands.togglePlayPauseCommand,
            commands.togglePlayPauseCommand.addTarget(handler: Self.remoteCommand { [weak self] _ in
                self?.togglePlay()
            })
        ))
        remoteCommandTargets.append((
            commands.changePlaybackPositionCommand,
            commands.changePlaybackPositionCommand.addTarget(handler: Self.remoteCommand { [weak self] position in
                guard let self, let position, let player = self.player else { return }
                let clamped = position.clamped(0, max(self.duration, position))
                player.seek(
                    to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
                self.elapsed = clamped
            })
        ))

        session.becomeActiveIfPossible(completion: nil)
        nowPlaying = session
    }

    nonisolated private static func remoteCommand(
        _ action: @escaping @Sendable @MainActor (_ position: Double?) -> Void
    ) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor in
                action(position)
            }
            return .success
        }
    }

    // MARK: - Keyframes

    private func readFrames(_ asset: AVAsset, itemID: String) {
        framesTask?.cancel()
        let extractor = customFrameExtractor
        framesTask = Task { [weak self] in
            let read: [CGImage]
            if let extractor {
                read = await extractor(asset)
            } else {
                read = await Self.generateKeyframes(for: asset, count: Self.frameCount)
            }
            guard let self, !Task.isCancelled, !read.isEmpty else { return }
            self.keyframeCache.store(read, for: itemID)
            if self.itemID == itemID {
                self.frames = read
            }
        }
    }

    nonisolated static func generateKeyframes(for asset: AVAsset, count: Int = PhoneVideoPlayback.frameCount) async -> [CGImage] {
        guard count > 0,
              let seconds = try? await asset.load(.duration).seconds,
              seconds.isFinite,
              seconds > 0 else {
            return []
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        let spacing = CMTime(seconds: seconds / Double(count), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = spacing
        generator.requestedTimeToleranceAfter = spacing
        let times = (0..<count).map { index in
            CMTime(seconds: seconds * (Double(index) + 0.5) / Double(count), preferredTimescale: 600)
        }
        var read: [CGImage] = []
        for await result in generator.images(for: times) {
            if Task.isCancelled { return [] }
            if let image = try? result.image {
                read.append(image)
            }
        }
        return read
    }

    isolated deinit {
        release()
    }

    // MARK: - Cleanup

    private func release() {
        // PFLICHT: Zuerst alle Player über `nowPlayingSession.removePlayer(_:)` abmelden,
        // bevor der Player freigegeben wird!
        if let nowPlaying {
            for entry in remoteCommandTargets {
                entry.command.removeTarget(entry.target)
            }
            remoteCommandTargets.removeAll()
            for activePlayer in nowPlaying.players {
                nowPlaying.removePlayer(activePlayer)
                removedNowPlayingPlayersCount += 1
            }
        }
        nowPlaying = nil
        player?.currentItem?.nowPlayingInfo = nil
        lastNowPlayingInfo = nil

        framesTask?.cancel()
        framesTask = nil
        frames = []

        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        timeObserver = nil
        endObserver = nil
        observations.removeAll()
        player = nil
        itemID = nil
        isPlaying = false
        elapsed = 0
        duration = 0
        scrubbing = nil
        resumeAfterScrub = false
    }

    private func timeChanged(_ seconds: Double) {
        if let player {
            isPlaying = player.timeControlStatus != .paused
        }
        guard scrubbing == nil else { return }
        elapsed = seconds
    }
}

private extension Double {
    var finiteOrZero: Double { isFinite && self >= 0 ? self : 0 }

    func clamped(_ lower: Double, _ upper: Double) -> Double {
        Swift.min(upper, Swift.max(lower, self))
    }
}
