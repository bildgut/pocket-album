import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Nuke
import os
import SwiftUI
import UIKit

/// Wiedergabeart für ein Live Photo im iOS-Viewer.
enum PhoneLivePhotoPlayKind: Equatable, Sendable {
    /// Kurzer 0,6-s-Glimpse bis zum Key-Photo (stumm, mit 0,17 s Ease-Out auf 0,7× und 0,25 s Fade).
    case glimpse
    /// Vollständiger Clip von Anfang bis Ende mit Ton (Fade-Out in `LiveMotions.Timing.settle`).
    case whole
}

/// Zustand der Live-Photo-Zustandsmaschine im iOS-Viewer.
enum PhoneLivePhotoPlaybackState: Equatable, Sendable {
    case idle
    case loading(PhoneLivePhotoPlayKind)
    case playing(PhoneLivePhotoPlayKind)
    case settling
}

/// Kurze Einblendung oben im Viewer beim Umschalten des globalen Auto-Glimpse-Schalters.
struct PhoneLivePhotoNotice: Equatable, Identifiable {
    let id: UUID
    let autoPlayEnabled: Bool

    init(autoPlayEnabled: Bool, id: UUID = UUID()) {
        self.id = id
        self.autoPlayEnabled = autoPlayEnabled
    }
}

/// Steuert Live Photos im iOS-Einzelbild-Viewer (`PhoneAssetView`) analog zu Verso & Mac:
/// - Öffnen aus dem Grid bleibt still (kein automatischer Glimpse).
/// - Wischen zu einer Nachbarseite löst einen 0,6-s-Glimpse über `LiveMotions.shared` aus
///   (`Timing.glimpseLead`, `glimpseGrace = 0.1s`, Ease-Out auf `0.7x` für `Timing.glimpseEase`,
///   danach `Timing.glimpseSettle` Fade-Out und erst nach Abschluss des Fades Zurückspulen aufs
///   Key-Photo — kein Flash).
/// - Gedrückthalten (`LongPress` / Hold) oder Tap auf das `LIVE`-Badge spielt den gesamten Clip mit Ton
///   (`Timing.settle`).
/// - Respektiert `"viewer.livePhotosStill"` in `AppEnvironment.defaults` sowie
///   `UIAccessibility.isReduceMotionEnabled` (kein automatischer Glimpse bei Reduce Motion,
///   manuelles Full Play bleibt nutzbar).
@MainActor
@Observable
final class PhoneLivePhotoController {

    // MARK: - Constants & Keys

    nonisolated static let stillDefaultsKey = "viewer.livePhotosStill"
    nonisolated static let glimpseGrace: TimeInterval = 0.1

    private static let log = Logger(subsystem: "com.ralksta.pocketalbum", category: "livephoto")

    // MARK: - Dependencies

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let reduceMotionProvider: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let glimpseGraceInterval: TimeInterval
    @ObservationIgnored private var customLoadMotion: (@Sendable (String) async throws -> LiveMotions.Motion)?
    @ObservationIgnored private var customMatchKeyPhoto: (@Sendable (CGImage, LiveMotions.Motion) async -> CMTime?)?
    @ObservationIgnored private var customLoadPreviewImage: (@MainActor @Sendable (String) async -> CGImage?)?

    @ObservationIgnored private var apiClient: ImmichAPIClient?
    @ObservationIgnored private weak var pipeline: ImagePipeline?
    @ObservationIgnored private var isOffline = false

    // MARK: - Layer & Playback Resources

    /// Überlagert das Foto exakt im `.resizeAspect`-Rahmen; Zoom/Pan wirken gemeinsam.
    @ObservationIgnored let playerLayer: AVPlayerLayer = {
        let layer = AVPlayerLayer()
        layer.videoGravity = .resizeAspect
        layer.opacity = 0
        return layer
    }()

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var playerItemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var endNotificationObserver: NSObjectProtocol?
    @ObservationIgnored private var boundaryTimeObserver: Any?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var keyPhotoMatchTask: Task<Void, Never>?
    @ObservationIgnored private var prefetchTasks: [String: Task<Void, Never>] = [:]

    @ObservationIgnored private var currentMotion: LiveMotions.Motion?
    @ObservationIgnored private var matchedKeyPhoto: CMTime?
    @ObservationIgnored private var pendingKind: PhoneLivePhotoPlayKind?
    @ObservationIgnored private var playingKind: PhoneLivePhotoPlayKind?
    @ObservationIgnored private var glimpseDeadline: Date = .distantPast
    @ObservationIgnored private var cuedForGlimpse = false
    @ObservationIgnored private var playbackGeneration = 0
    @ObservationIgnored private var pendingFadeGeneration: Int?
    @ObservationIgnored private var arrivalGeneration = 0
    @ObservationIgnored private var arrivalWasStep = false
    @ObservationIgnored private var didActivateAudioSession = false
    @ObservationIgnored private var released = false

    // MARK: - Observable State

    private(set) var currentAssetId: String?
    private(set) var currentVideoId: String?
    private(set) var playbackState: PhoneLivePhotoPlaybackState = .idle
    private(set) var isWaitingForWholePlay = false
    private(set) var isUnavailable = false
    private(set) var isLayerVisible = false
    private(set) var isMotionReady = false
    private(set) var isStillPreferred: Bool
    private(set) var liveNotice: PhoneLivePhotoNotice?

    // MARK: - Diagnostics / Testable State

    private(set) var isPendingPostFadeRewind = false
    private(set) var lastStopSettlingDuration: TimeInterval?
    private(set) var lastPlaybackWasMuted: Bool?
    private(set) var lastPlaybackVolume: Float?
    private(set) var lastRequestedSeek: (reason: String, time: CMTime)?
    private(set) var glimpseEaseApplied = false
    private(set) var prefetchedVideoIDs: Set<String> = []
    private(set) var didSkipLateGlimpse = false

    var isLivePhoto: Bool { currentVideoId != nil }
    var isPlayingWhole: Bool {
        playbackState == .playing(.whole) || playbackState == .loading(.whole)
    }
    var isReduceMotionEnabled: Bool { reduceMotionProvider() }
    var shouldAutoGlimpse: Bool { !isStillPreferred && !isReduceMotionEnabled }

    /// Key-Photo-Zeitpunkt des aktuellen Clips (Marker oder Graustufen-Match).
    var resolvedKeyPhotoTime: CMTime? { currentMotion?.keyPhoto ?? matchedKeyPhoto }

    // MARK: - Init

    init(
        defaults: UserDefaults = AppEnvironment.defaults,
        reduceMotion: @escaping @MainActor () -> Bool = { UIAccessibility.isReduceMotionEnabled },
        now: @escaping () -> Date = Date.init,
        glimpseGrace: TimeInterval = PhoneLivePhotoController.glimpseGrace,
        loadMotion: (@Sendable (String) async throws -> LiveMotions.Motion)? = nil,
        matchKeyPhoto: (@Sendable (CGImage, LiveMotions.Motion) async -> CMTime?)? = nil,
        loadPreviewImage: (@MainActor @Sendable (String) async -> CGImage?)? = nil
    ) {
        self.defaults = defaults
        self.reduceMotionProvider = reduceMotion
        self.now = now
        self.glimpseGraceInterval = glimpseGrace
        self.customLoadMotion = loadMotion
        self.customMatchKeyPhoto = matchKeyPhoto
        self.customLoadPreviewImage = loadPreviewImage
        self.isStillPreferred = defaults.bool(forKey: Self.stillDefaultsKey)
    }

    // MARK: - Request Builder (API-Key & Bearer)

    /// Baut den authentifizierten `URLRequest` für `LiveMotions.shared.motion(_:request:)`
    /// inkl. Bearer-Auth-Support über `apiClient.authHeaders`.
    nonisolated static func motionRequest(videoId: String, apiClient: ImmichAPIClient) -> URLRequest {
        var request = URLRequest(url: apiClient.originalURL(assetId: videoId))
        apiClient.applyAuthHeaders(to: &request)
        return request
    }

    // MARK: - Configuration & Arrival

    func configure(apiClient: ImmichAPIClient?, pipeline: ImagePipeline?, isOffline: Bool) {
        self.apiClient = apiClient
        self.pipeline = pipeline
        self.isOffline = isOffline
    }

    /// Reagiert auf das Öffnen (`isStep == false`) oder das Wischen (`isStep == true`) zu `assetId`.
    func arrive(assetId: String, livePhotoVideoId: String?, isStep: Bool) {
        released = false
        isStillPreferred = defaults.bool(forKey: Self.stillDefaultsKey)

        tearDownCurrentAsset()
        arrivalGeneration &+= 1
        arrivalWasStep = isStep
        glimpseDeadline = isStep ? now().addingTimeInterval(glimpseGraceInterval) : .distantPast
        currentAssetId = assetId

        guard let videoId = livePhotoVideoId, !videoId.isEmpty else {
            currentVideoId = nil
            return
        }

        currentVideoId = videoId

        if isStep && shouldAutoGlimpse {
            requestGlimpse()
        } else if shouldAutoGlimpse {
            beginLoadIfNeeded()
        }
    }

    /// Ergänzt die Live-Photo-Video-ID nachträglich (z. B. nach `getAssetDetail`), ohne Flash beim Öffnen.
    func updateLivePhotoVideoIdIfNeeded(_ videoID: String?, for assetId: String) {
        guard !released, currentAssetId == assetId, currentVideoId == nil else { return }
        guard let videoID, !videoID.isEmpty else { return }
        currentVideoId = videoID
        if arrivalWasStep && shouldAutoGlimpse && now() <= glimpseDeadline {
            beginPlay(.glimpse)
        } else if shouldAutoGlimpse {
            beginLoadIfNeeded()
        }
    }

    // MARK: - Playback Controls

    /// Startet den vollständigen Live-Photo-Clip mit Ton (`LongPress` oder Tap auf `LIVE`).
    /// Bleibt auch aktiv, wenn „Bewegung reduzieren“ oder `viewer.livePhotosStill` eingeschaltet ist.
    func playWhole() {
        guard !released, currentVideoId != nil, !isUnavailable else { return }
        if playingKind == .whole || pendingKind == .whole { return }
        beginPlay(.whole)
    }

    /// Stoppt eine laufende Vollwiedergabe sanft über `LiveMotions.Timing.settle` (0,3 s).
    func stopWhole() {
        guard playingKind == .whole || pendingKind == .whole else { return }
        stopPlayback(settling: LiveMotions.Timing.settle)
    }

    /// Schaltet Vollwiedergabe ein/aus (Tap auf `LIVE`).
    func toggleWholePlay() {
        guard currentVideoId != nil else { return }
        if isPlayingWhole {
            stopWhole()
        } else {
            playWhole()
        }
    }

    /// Stoppt jede aktive Wiedergabe sofort (z. B. beim Ziehen/Pinch-Dismiss oder Seitenwechsel).
    func stopAll(settling: TimeInterval = 0) {
        if playingKind != nil || pendingKind != nil || isLayerVisible {
            stopPlayback(settling: settling)
        } else {
            deactivateAudioSessionIfNeeded()
        }
    }

    // MARK: - Global Setting (`viewer.livePhotosStill`)

    func toggleStillPreference() {
        setStillPreference(!defaults.bool(forKey: Self.stillDefaultsKey), showNotice: true)
    }

    func setStillPreference(_ still: Bool, showNotice: Bool = false) {
        defaults.set(still, forKey: Self.stillDefaultsKey)
        isStillPreferred = still
        if still {
            if playingKind == .glimpse || pendingKind == .glimpse {
                stopPlayback(settling: LiveMotions.Timing.glimpseSettle)
            }
        } else if !isReduceMotionEnabled, currentVideoId != nil {
            beginLoadIfNeeded()
        }
        if showNotice {
            liveNotice = PhoneLivePhotoNotice(autoPlayEnabled: !still)
        }
    }

    func dismissNotice(_ notice: PhoneLivePhotoNotice) {
        if liveNotice?.id == notice.id {
            liveNotice = nil
        }
    }

    // MARK: - Neighbor Prefetch (index ± 1)

    /// Berechnet die unmittelbaren Nachbar-Video-IDs (`index + 1`, `index - 1`) aus den bekannten Mapping-Daten.
    static func neighborVideoIDs(
        around index: Int,
        entries: [PhoneAlbumGridEintrag],
        videoIDByAssetID: [String: String]
    ) -> [String] {
        guard !entries.isEmpty else { return [] }
        let neighborIndices = [index + 1, index - 1].filter { $0 >= 0 && $0 < entries.count }
        var videoIDs: [String] = []
        var seen = Set<String>()
        for idx in neighborIndices {
            let entry = entries[idx]
            guard !entry.isVideo,
                  let videoID = videoIDByAssetID[entry.id],
                  !videoID.isEmpty,
                  seen.insert(videoID).inserted else { continue }
            videoIDs.append(videoID)
        }
        return videoIDs
    }

    /// Lädt die Bewegungsvideos der unmittelbaren Nachbarn (`index ± 1`) über `LiveMotions.shared` vor.
    func prefetchNeighbors(videoIDs targetIDs: [String]) {
        guard !released else { return }
        guard shouldAutoGlimpse, !isOffline else {
            cancelAllPrefetches()
            return
        }

        let targetSet = Set(targetIDs)

        for (videoId, task) in prefetchTasks where !targetSet.contains(videoId) {
            task.cancel()
            prefetchTasks.removeValue(forKey: videoId)
        }
        prefetchedVideoIDs = prefetchedVideoIDs.intersection(targetSet)

        for videoId in targetIDs where prefetchTasks[videoId] == nil && !prefetchedVideoIDs.contains(videoId) {
            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.resolveMotion(videoId: videoId)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self.prefetchedVideoIDs.insert(videoId)
                        self.prefetchTasks.removeValue(forKey: videoId)
                    }
                } catch {
                    await MainActor.run {
                        self.prefetchTasks[videoId] = nil
                    }
                }
            }
            prefetchTasks[videoId] = task
        }
    }

    // MARK: - Teardown & Release

    isolated deinit {
        release()
    }

    /// Gibt alle laufenden Downloads, Prefetches, Observer und den `AVPlayer` beim Verlassen frei.
    func release() {
        released = true
        liveNotice = nil
        cancelAllPrefetches()
        tearDownCurrentAsset()
        deactivateAudioSessionIfNeeded()
        currentAssetId = nil
        currentVideoId = nil
    }

    /// Schließt einen laufenden Fade-Out explizit ab (unterstützt deterministische Unit-Tests).
    func completePendingFadeOut() {
        guard let generation = pendingFadeGeneration else { return }
        finishFadeOut(generation: generation)
    }

    // MARK: - Private State Machine

    private func requestGlimpse() {
        glimpseDeadline = now().addingTimeInterval(glimpseGraceInterval)
        didSkipLateGlimpse = false
        beginPlay(.glimpse)
    }

    private func beginPlay(_ kind: PhoneLivePhotoPlayKind) {
        guard !released, currentVideoId != nil, !isUnavailable else { return }
        beginLoadIfNeeded()

        guard let player, player.currentItem?.status == .readyToPlay else {
            pendingKind = kind
            playbackState = .loading(kind)
            isWaitingForWholePlay = (kind == .whole)
            return
        }

        startPlayback(kind, player: player)
    }

    private func beginLoadIfNeeded() {
        guard !released,
              player == nil,
              loadTask == nil,
              !isUnavailable,
              let videoId = currentVideoId else { return }

        let expectedAssetId = currentAssetId
        let expectedArrival = arrivalGeneration

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let motion = try await self.resolveMotion(videoId: videoId)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !self.released,
                          self.arrivalGeneration == expectedArrival,
                          self.currentAssetId == expectedAssetId,
                          self.currentVideoId == videoId else { return }
                    self.attach(motion: motion, assetId: expectedAssetId)
                }
            } catch {
                if error is CancellationError { return }
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
                Self.log.error("Live Photo Clip konnte nicht geladen werden: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard !self.released,
                          self.arrivalGeneration == expectedArrival,
                          self.currentAssetId == expectedAssetId else { return }
                    self.markFailed()
                }
            }
        }
    }

    private func resolveMotion(videoId: String) async throws -> LiveMotions.Motion {
        if let customLoadMotion {
            return try await customLoadMotion(videoId)
        }
        guard let apiClient else {
            throw APIError.operationFailed("Kein API-Client für Live Photo konfiguriert.")
        }
        let request = Self.motionRequest(videoId: videoId, apiClient: apiClient)
        return try await LiveMotions.shared.motion(videoId, request: request)
    }

    private func resolveKeyPhoto(matching image: CGImage, in motion: LiveMotions.Motion) async -> CMTime? {
        if let customMatchKeyPhoto {
            return await customMatchKeyPhoto(image, motion)
        }
        return await LiveMotions.shared.keyPhoto(matching: image, in: motion)
    }

    private func loadPreviewImage(assetId: String) async -> CGImage? {
        if let customLoadPreviewImage {
            return await customLoadPreviewImage(assetId)
        }
        guard let apiClient else { return nil }
        let pipeline = self.pipeline ?? .shared
        for size in [ThumbnailSize.preview, ThumbnailSize.thumbnail] {
            let url = apiClient.thumbnailURL(assetId: assetId, size: size)
            let req = ImageRequest(url: url)
            if let cached = pipeline.cache[req]?.image.cgImage {
                return cached
            }
        }
        let previewURL = apiClient.thumbnailURL(assetId: assetId, size: .preview)
        if let image = try? await pipeline.image(for: previewURL) {
            return image.cgImage
        }
        return nil
    }

    private func attach(motion: LiveMotions.Motion, assetId: String?) {
        loadTask = nil
        guard player == nil, !released else { return }
        currentMotion = motion

        if motion.keyPhoto == nil, let assetId {
            let expectedArrival = arrivalGeneration
            keyPhotoMatchTask = Task { [weak self] in
                guard let self else { return }
                guard let preview = await self.loadPreviewImage(assetId: assetId),
                      !Task.isCancelled else { return }
                let key = await self.resolveKeyPhoto(matching: preview, in: motion)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !self.released,
                          self.arrivalGeneration == expectedArrival,
                          self.currentMotion?.file == motion.file else { return }
                    self.matchedKeyPhoto = key
                    if self.playingKind == nil {
                        self.cueGlimpse()
                    }
                }
            }
        }

        let item = AVPlayerItem(url: motion.file)
        item.videoApertureMode = .encodedPixels
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.isMuted = true

        // KVO-Wert immer direkt am beobachteten Objekt lesen (CLAUDE.md / iOS 26).
        playerItemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            Task { @MainActor [weak self] in
                self?.handlePlayerItemStatus(status)
            }
        }

        endNotificationObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let activeKind = self.playingKind else { return }
                let settle = activeKind == .glimpse ? LiveMotions.Timing.glimpseSettle : LiveMotions.Timing.settle
                self.stopPlayback(settling: settle)
            }
        }

        playerLayer.player = avPlayer
        self.player = avPlayer
    }

    private func handlePlayerItemStatus(_ status: AVPlayerItem.Status) {
        switch status {
        case .readyToPlay:
            isMotionReady = true
            isWaitingForWholePlay = false
            if pendingKind == .glimpse && now() > glimpseDeadline {
                pendingKind = nil
                didSkipLateGlimpse = true
                playbackState = .idle
            }
            guard let kind = pendingKind, let player else {
                cueGlimpse()
                return
            }
            pendingKind = nil
            startPlayback(kind, player: player)
        case .failed:
            markFailed()
        default:
            break
        }
    }

    private func markFailed() {
        loadTask = nil
        tearDownPlayerResources()
        isUnavailable = true
        playbackState = .idle
        isWaitingForWholePlay = false
    }

    private func startPlayback(_ kind: PhoneLivePhotoPlayKind, player: AVPlayer) {
        playbackGeneration &+= 1
        pendingFadeGeneration = nil
        isPendingPostFadeRewind = false
        glimpseEaseApplied = false
        removeTimeObserver()
        playingKind = kind
        pendingKind = nil
        isWaitingForWholePlay = false
        playbackState = .playing(kind)

        let generation = playbackGeneration
        let startTime: CMTime

        switch kind {
        case .glimpse:
            guard let duration = player.currentItem?.duration,
                  duration.isNumeric,
                  duration.seconds > 0 else {
                playingKind = nil
                playbackState = .idle
                return
            }
            let key = LiveMotions.keyPhoto(resolvedKeyPhotoTime, duration: duration)
            let targetStart = LiveMotions.glimpseStart(resolvedKeyPhotoTime, duration: duration)
            let easingTime = CMTime(
                seconds: max(0, key.seconds - LiveMotions.Timing.glimpseEase),
                preferredTimescale: 600
            )
            player.isMuted = true
            player.volume = 0
            lastPlaybackWasMuted = true
            lastPlaybackVolume = 0

            var boundaryTimes: [NSValue] = []
            let startsAlreadyInEaseWindow = easingTime.seconds <= targetStart.seconds + 0.01
            if !startsAlreadyInEaseWindow {
                boundaryTimes.append(NSValue(time: easingTime))
            }
            boundaryTimes.append(NSValue(time: key))

            boundaryTimeObserver = player.addBoundaryTimeObserver(
                forTimes: boundaryTimes,
                queue: .main
            ) { [weak self, weak player] in
                Task { @MainActor [weak self, weak player] in
                    guard let self,
                          let player,
                          self.player === player,
                          self.playbackGeneration == generation,
                          self.playingKind == .glimpse else { return }

                    if player.currentTime().seconds >= key.seconds - 0.02 {
                        self.stopPlayback(settling: LiveMotions.Timing.glimpseSettle)
                    } else {
                        player.rate = LiveMotions.Timing.glimpseEaseRate
                        self.glimpseEaseApplied = true
                    }
                }
            }

            if cuedForGlimpse {
                cuedForGlimpse = false
                showLayerImmediately()
                if startsAlreadyInEaseWindow {
                    player.playImmediately(atRate: LiveMotions.Timing.glimpseEaseRate)
                    glimpseEaseApplied = true
                } else {
                    player.play()
                }
                return
            }
            startTime = targetStart

        case .whole:
            startTime = .zero
            activateAudioSessionForWholePlay()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            player.isMuted = false
            player.volume = 1.0
            lastPlaybackWasMuted = false
            lastPlaybackVolume = 1.0
        }

        cuedForGlimpse = false
        lastRequestedSeek = ("play-\(kind)", startTime)
        player.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            guard finished else { return }
            Task { @MainActor [weak self, weak player] in
                guard let self,
                      let player,
                      self.player === player,
                      self.playbackGeneration == generation,
                      self.playingKind == kind else { return }
                self.showLayerImmediately()
                if kind == .glimpse,
                   let duration = player.currentItem?.duration,
                   duration.isNumeric, duration.seconds > 0 {
                    let key = LiveMotions.keyPhoto(self.resolvedKeyPhotoTime, duration: duration)
                    let easing = max(0, key.seconds - LiveMotions.Timing.glimpseEase)
                    if easing <= startTime.seconds + 0.01 {
                        player.playImmediately(atRate: LiveMotions.Timing.glimpseEaseRate)
                        self.glimpseEaseApplied = true
                        return
                    }
                }
                player.play()
            }
        }
    }

    private func showLayerImmediately() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = 1
        CATransaction.commit()
        isLayerVisible = true
    }

    /// Blendet das Video aus und spult **erst nach Ende des Fades** auf `glimpseStart` zurück (kein Flash).
    private func stopPlayback(settling: TimeInterval) {
        let generation = playbackGeneration
        let wasWhole = (playingKind == .whole || pendingKind == .whole)
        playingKind = nil
        pendingKind = nil
        isWaitingForWholePlay = false
        removeTimeObserver()
        player?.pause()
        if wasWhole {
            deactivateAudioSessionIfNeeded()
        }

        lastStopSettlingDuration = settling

        guard isLayerVisible || playerLayer.opacity > 0 else {
            isLayerVisible = false
            playbackState = .idle
            isPendingPostFadeRewind = false
            pendingFadeGeneration = nil
            cueGlimpse()
            return
        }

        isLayerVisible = false
        if settling <= 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.opacity = 0
            CATransaction.commit()
            playbackState = .idle
            isPendingPostFadeRewind = false
            pendingFadeGeneration = nil
            cueGlimpse()
            return
        }

        playbackState = .settling
        isPendingPostFadeRewind = true
        pendingFadeGeneration = generation

        CATransaction.begin()
        CATransaction.setAnimationDuration(settling)
        CATransaction.setCompletionBlock { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.finishFadeOut(generation: generation)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.finishFadeOut(generation: generation)
                }
            }
        }
        playerLayer.opacity = 0
        CATransaction.commit()
    }

    private func finishFadeOut(generation: Int) {
        guard !released,
              pendingFadeGeneration == generation,
              playbackGeneration == generation,
              playingKind == nil else { return }
        pendingFadeGeneration = nil
        isPendingPostFadeRewind = false
        playbackState = .idle
        cueGlimpse()
    }

    /// Spult das Video im Hintergrund (bei `opacity == 0`) auf den Glimpse-Start vor dem Key-Photo.
    private func cueGlimpse() {
        guard !released,
              !isPendingPostFadeRewind,
              playingKind == nil,
              let player,
              let duration = player.currentItem?.duration,
              duration.isNumeric,
              duration.seconds > 0 else { return }

        cuedForGlimpse = false
        let target = LiveMotions.glimpseStart(resolvedKeyPhotoTime, duration: duration)
        lastRequestedSeek = ("cueGlimpse", target)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            guard finished else { return }
            Task { @MainActor [weak self, weak player] in
                guard let self,
                      let player,
                      self.player === player,
                      self.playingKind == nil else { return }
                self.cuedForGlimpse = true
            }
        }
    }

    private func removeTimeObserver() {
        if let observer = boundaryTimeObserver {
            player?.removeTimeObserver(observer)
            boundaryTimeObserver = nil
        }
    }

    private func tearDownCurrentAsset() {
        playbackGeneration &+= 1
        pendingFadeGeneration = nil
        isPendingPostFadeRewind = false
        loadTask?.cancel()
        loadTask = nil
        keyPhotoMatchTask?.cancel()
        keyPhotoMatchTask = nil
        tearDownPlayerResources()
        isUnavailable = false
        isMotionReady = false
        playbackState = .idle
        isWaitingForWholePlay = false
        didSkipLateGlimpse = false
        glimpseEaseApplied = false
        arrivalWasStep = false
    }

    private func tearDownPlayerResources() {
        playingKind = nil
        pendingKind = nil
        cuedForGlimpse = false
        removeTimeObserver()
        player?.pause()
        if let observer = endNotificationObserver {
            NotificationCenter.default.removeObserver(observer)
            endNotificationObserver = nil
        }
        playerItemStatusObserver?.invalidate()
        playerItemStatusObserver = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = 0
        playerLayer.player = nil
        CATransaction.commit()

        isLayerVisible = false
        player = nil
        currentMotion = nil
        matchedKeyPhoto = nil
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
        prefetchedVideoIDs.removeAll()
    }

    private func activateAudioSessionForWholePlay() {
        guard !didActivateAudioSession else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
            didActivateAudioSession = true
        } catch {
            Self.log.error("AVAudioSession für Live Photo fehlgeschlagen: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func deactivateAudioSessionIfNeeded() {
        guard didActivateAudioSession else { return }
        didActivateAudioSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - SwiftUI Overlay & Badge Views

/// Legt den `AVPlayerLayer` deckungsgleich über die eingepasste Fotoansicht (`.resizeAspect`),
/// sodass Zoom, Pan und Übergangsanimationen gemeinsam wirken.
struct PhoneLivePhotoOverlay: UIViewRepresentable {
    let controller: PhoneLivePhotoController

    func makeUIView(context: Context) -> LiveLayerHostView {
        let view = LiveLayerHostView()
        view.attach(playerLayer: controller.playerLayer)
        return view
    }

    func updateUIView(_ view: LiveLayerHostView, context: Context) {
        view.attach(playerLayer: controller.playerLayer)
    }

    static func dismantleUIView(_ view: LiveLayerHostView, coordinator: ()) {
        view.detach()
    }

    final class LiveLayerHostView: UIView {
        private weak var attachedLayer: AVPlayerLayer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

        func attach(playerLayer: AVPlayerLayer) {
            if playerLayer.superlayer !== layer {
                playerLayer.removeFromSuperlayer()
                layer.addSublayer(playerLayer)
            }
            attachedLayer = playerLayer
            fitPlayerLayer()
        }

        func detach() {
            if attachedLayer?.superlayer === layer {
                attachedLayer?.removeFromSuperlayer()
            }
            attachedLayer = nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            fitPlayerLayer()
        }

        private func fitPlayerLayer() {
            guard let attachedLayer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            attachedLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

/// `LIVE`-Badge oben links im iOS-Viewer:
/// - Kurzer Tap oder gedrückt halten spielt den gesamten Live-Photo-Clip mit Ton ab
///   (auch bei aktivem „Bewegung reduzieren“ oder `viewer.livePhotosStill`).
/// - Über das Pfeil-Menü bzw. Kontextmenü lässt sich `"viewer.livePhotosStill"` in
///   `AppEnvironment.defaults` global für das Wischen umschalten.
struct PhoneLivePhotoBadge: View {
    let controller: PhoneLivePhotoController
    @AppStorage(PhoneLivePhotoController.stillDefaultsKey, store: AppEnvironment.defaults)
    private var livePhotosStill = false
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion

    @State private var pressStartDate: Date?
    @State private var wasPlayingWholeAtPressStart = false

    private var reduceMotion: Bool {
        envReduceMotion || controller.isReduceMotionEnabled
    }

    private var autoGlimpseActive: Bool {
        !livePhotosStill && !reduceMotion
    }

    var body: some View {
        HStack(spacing: 0) {
            livePlayArea
            Divider()
                .frame(height: 14)
                .opacity(0.35)
            optionsMenu
        }
        .foregroundStyle(controller.isPlayingWhole ? AnyShapeStyle(.black) : AnyShapeStyle(.white))
        .glassEffect(
            controller.isPlayingWhole
                ? .regular.tint(.yellow).interactive()
                : .regular.interactive(),
            in: .capsule
        )
        .deferredContextMenu {
            stillPreferenceToggleButton
        }
    }

    private var livePlayArea: some View {
        HStack(spacing: 5) {
            if controller.isWaitingForWholePlay {
                ProgressView()
                    .controlSize(.mini)
                    .tint(controller.isPlayingWhole ? .black : .white)
            } else {
                Image(systemName: controller.isPlayingWhole
                      ? "livephoto.play"
                      : (autoGlimpseActive && !controller.isUnavailable ? "livephoto" : "livephoto.slash"))
                    .foregroundStyle(controller.isPlayingWhole
                                     ? Color.black
                                     : (autoGlimpseActive ? Marke.sonne : Color.white.opacity(0.8)))
            }
            Text(verbatim: Self.liveTitle)
                .font(.footnote.weight(.semibold))
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .opacity(controller.isUnavailable ? 0.5 : 1)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !controller.isUnavailable, pressStartDate == nil else { return }
                    pressStartDate = Date()
                    wasPlayingWholeAtPressStart = controller.isPlayingWhole
                    if !wasPlayingWholeAtPressStart {
                        controller.playWhole()
                    }
                }
                .onEnded { _ in
                    guard let started = pressStartDate else { return }
                    let held = Date().timeIntervalSince(started)
                    pressStartDate = nil
                    if wasPlayingWholeAtPressStart {
                        controller.stopWhole()
                    } else if held >= 0.35 {
                        controller.stopWhole()
                    }
                }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(verbatim: Self.playAccessibilityLabel))
        .accessibilityAction {
            controller.toggleWholePlay()
        }
    }

    private var optionsMenu: some View {
        Menu {
            stillPreferenceToggleButton
            if reduceMotion {
                Text(verbatim: Self.reduceMotionText)
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(controller.isPlayingWhole ? Color.black : Color.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .frame(minWidth: 28, minHeight: 34)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: Self.optionsAccessibilityLabel))
    }

    @ViewBuilder
    private var stillPreferenceToggleButton: some View {
        Button {
            controller.toggleStillPreference()
        } label: {
            if livePhotosStill {
                Label(Self.autoPlayText, systemImage: "livephoto")
            } else {
                Label(Self.stayStillText, systemImage: "livephoto.slash")
            }
        }
        .disabled(reduceMotion)
    }

    private static let liveTitle = "LIVE"
    private static let playAccessibilityLabel = String(localized: "Play Live Photo")
    private static let optionsAccessibilityLabel = String(localized: "Live Photo Options")
    private static let autoPlayText = String(localized: "Play briefly when swiping")
    private static let stayStillText = String(localized: "Keep still when swiping")
    private static let reduceMotionText = String(localized: "Auto-play when swiping is off because Reduce Motion is enabled.")
}

/// Kurze Bestätigung oben im Viewer beim Umschalten des Auto-Glimpse-Schalters.
struct PhoneLivePhotoNoticeView: View {
    let notice: PhoneLivePhotoNotice
    let onDismiss: (PhoneLivePhotoNotice) -> Void

    var body: some View {
        Text(verbatim: notice.autoPlayEnabled ? Self.liveOnText : Self.liveOffText)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(notice.autoPlayEnabled ? AnyShapeStyle(.black) : AnyShapeStyle(.white))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(
                notice.autoPlayEnabled ? .regular.tint(.yellow) : .regular,
                in: .capsule
            )
            .accessibilityLabel(Text(verbatim: notice.autoPlayEnabled ? Self.liveOnAnnouncement : Self.liveOffAnnouncement))
            .task(id: notice.id) {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: notice.autoPlayEnabled ? Self.liveOnAnnouncement : Self.liveOffAnnouncement
                )
                try? await Task.sleep(for: .seconds(1.5))
                onDismiss(notice)
            }
    }

    private static let liveOnText = "LIVE"
    private static let liveOffText = String(localized: "LIVE OFF")
    private static let liveOnAnnouncement = String(localized: "Live Photos on")
    private static let liveOffAnnouncement = String(localized: "Live Photos off")
}
