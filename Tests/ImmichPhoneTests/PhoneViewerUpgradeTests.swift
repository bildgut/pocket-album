import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import MediaPlayer
import SwiftData
import Testing
import UIKit
@testable import ImmichPhone

// MARK: - Hilfsfunktionen für Video- & Live-Photo-Tests

private final class ViewerUpgradeMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var recordedRequests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))? = Self.lock.withLock {
            Self.recordedRequests.append(request)
            return Self.handler
        }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func reset() {
        lock.withLock {
            handler = nil
            recordedRequests.removeAll()
        }
    }
}

@Suite("PhoneViewerUpgrade: VideoStream, Keyframe-LRU, NowPlaying, Live Photos & Callbacks", .serialized)
struct PhoneViewerUpgradeTests {

    private static func makeTempFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhoneViewerUpgradeTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeIsolatedDefaults() -> (suite: UserDefaults, name: String) {
        let name = "PhoneViewerUpgradeTest-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        suite.removePersistentDomain(forName: name)
        return (suite, name)
    }

    private static func makeTestCGImage(width: Int = 32, height: Int = 32) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private static func makePixelBuffer(width: Int = 64, height: Int = 64, brightness: UInt8 = 160) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, Int32(brightness), CVPixelBufferGetBytesPerRow(buffer) * height)
        }
        return buffer
    }

    private static func writeSyntheticVideo(
        to url: URL,
        metadataTime: CMTime? = CMTime(seconds: 0.75, preferredTimescale: 600),
        durationSeconds: Double = 1.2
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        videoInput.expectsMediaDataInRealTime = false
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        writer.add(videoInput)

        var metadataAdaptor: AVAssetWriterInputMetadataAdaptor?
        if metadataTime != nil {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.apple.quicktime.still-image-time",
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String
            ]
            var formatDesc: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: kCFAllocatorDefault,
                metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [spec] as CFArray,
                formatDescriptionOut: &formatDesc
            )
            let metaInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: formatDesc)
            metaInput.expectsMediaDataInRealTime = false
            metadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metaInput)
            writer.add(metaInput)
        }

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        if let metadataTime, let metadataAdaptor {
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier("mdta/com.apple.quicktime.still-image-time")
            item.dataType = kCMMetadataBaseDataType_SInt8 as String
            item.value = NSNumber(value: Int8(0))
            let range = CMTimeRange(start: metadataTime, duration: CMTime(seconds: 0.05, preferredTimescale: 600))
            metadataAdaptor.append(AVTimedMetadataGroup(items: [item], timeRange: range))
        }

        let count = max(4, Int(durationSeconds * 10))
        for idx in 0..<count {
            while !videoInput.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            let sec = durationSeconds * Double(idx) / Double(count)
            if let buffer = makePixelBuffer(brightness: UInt8(60 + (idx % 6) * 25)) {
                pixelAdaptor.append(buffer, withPresentationTime: CMTime(seconds: sec, preferredTimescale: 600))
            }
        }

        videoInput.markAsFinished()
        metadataAdaptor?.assetWriterInput.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: durationSeconds, preferredTimescale: 600))
        await writer.finishWriting()
        if let error = writer.error {
            throw error
        }
    }

    @MainActor
    private static func waitUntil(
        timeoutSeconds: TimeInterval = 4.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - 1. VideoStream & Lokaler Offline-Fast-Path

    @Test("Remote-Video nutzt immich-stream:// mit Auth-Headern, lokaler Offline-Pfad bleibt file://")
    func remoteStreamAndLocalOfflineFastPath() async throws {
        let baseURL = URL(string: "https://immich.example:2283")!
        let localURL = URL(fileURLWithPath: "/tmp/offline-video.mov")

        let apiKeyClient = ImmichAPIClient(baseURL: baseURL, apiKey: "api-secret-key")
        let oauthClient = ImmichAPIClient(baseURL: baseURL, apiKey: "", sessionToken: "oauth-bearer-xyz")

        // 1. Lokaler Offline-Pfad bleibt exakt file:// (ohne Stream-Wrapper und ohne HTTP-Header)
        let localSource = try #require(
            PhoneVideoStreamSource.resolve(
                assetId: "vid-1",
                localFile: localURL,
                localFailed: false,
                apiClient: apiKeyClient
            )
        )
        #expect(localSource.isLocal)
        #expect(localSource == .local(localURL))
        let localAsset = localSource.makeAsset()
        #expect(localAsset.url.scheme == "file")
        #expect(localAsset.url == localURL)

        // 2. Defekte lokale Datei (localFailed == true) fällt auf Server-Stream immich-stream:// zurück
        let fallbackSource = try #require(
            PhoneVideoStreamSource.resolve(
                assetId: "vid-1",
                localFile: localURL,
                localFailed: true,
                apiClient: apiKeyClient
            )
        )
        #expect(!fallbackSource.isLocal)
        if case .remote(let url, let headers) = fallbackSource {
            #expect(url.path() == "/api/assets/vid-1/video/playback")
            #expect(headers == ["x-api-key": "api-secret-key"])
        } else {
            Issue.record("Erwartet .remote-Quelle bei defektem lokalen Fallback")
        }

        // 3. Remote-Stream ohne lokale Datei mit Bearer-Token nutzt immich-stream:// + Authorization-Header
        ViewerUpgradeMockURLProtocol.reset()
        defer { ViewerUpgradeMockURLProtocol.reset() }

        let payload = Data("0123456789ABCDEF".utf8)
        ViewerUpgradeMockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 206,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "video/mp4",
                    "Content-Range": "bytes 0-1/\(payload.count)"
                ]
            )!
            return (response, Data(payload.prefix(2)))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ViewerUpgradeMockURLProtocol.self]
        let streamSession = StreamSession(sessionConfiguration: config)
        defer { streamSession.invalidate() }

        let remoteBearerSource = try #require(
            PhoneVideoStreamSource.resolve(
                assetId: "vid-bearer",
                localFile: nil,
                localFailed: false,
                apiClient: oauthClient
            )
        )
        let remoteAsset = remoteBearerSource.makeAsset(streamSession: streamSession)
        #expect(remoteAsset.url.scheme == VideoStream.scheme)
        #expect(remoteAsset.url.scheme == "immich-stream")

        _ = try? await remoteAsset.load(.isPlayable)
        let recorded = ViewerUpgradeMockURLProtocol.recordedRequests
        #expect(!recorded.isEmpty)
        #expect(recorded.first?.value(forHTTPHeaderField: "Authorization") == "Bearer oauth-bearer-xyz")
        #expect(recorded.first?.value(forHTTPHeaderField: "x-api-key") == nil)

        // 4. Weder lokale Datei noch Server -> nil
        #expect(
            PhoneVideoStreamSource.resolve(
                assetId: "vid-offline",
                localFile: nil,
                localFailed: false,
                apiClient: nil
            ) == nil
        )
    }

    // MARK: - 2. Keyframe-Cache (max 8 LRU) & PhoneVideoBar Zeitformat

    @Test("Keyframe-Cache fasst maximal 8 Videos und verdrängt per echtem LRU")
    func keyframeCacheMaxEightLRU() {
        var cache = PhoneVideoKeyframeCache()
        #expect(PhoneVideoKeyframeCache.defaultCapacity == 8)
        let img = Self.makeTestCGImage()

        for i in 1...8 {
            cache.store([img], for: "v\(i)")
        }
        #expect(cache.count == 8)
        #expect(cache.keysMostRecentLast == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8"])

        // Zugriff auf "v1" erneuert ihn ans Ende; damit wird "v2" der älteste Eintrag.
        #expect(cache.frames(for: "v1")?.count == 1)
        #expect(cache.keysMostRecentLast.last == "v1")

        // 9. Video speichert und verdrängt "v2", während "v1" erhalten bleibt.
        cache.store([img], for: "v9")
        #expect(cache.count == 8)
        #expect(cache.frames(for: "v2") == nil)
        #expect(cache.frames(for: "v1")?.count == 1)
        #expect(cache.frames(for: "v9")?.count == 1)
        #expect(cache.keysMostRecentLast == ["v3", "v4", "v5", "v6", "v7", "v8", "v1", "v9"])
    }

    @Test("PhoneVideoBar formatiert Laufzeiten konsistent und sicher")
    func videoBarFormattedTime() {
        #expect(PhoneVideoBar.formattedTime(0) == "0:00")
        #expect(PhoneVideoBar.formattedTime(42.9) == "0:42")
        #expect(PhoneVideoBar.formattedTime(3725) == "1:02:05")
        #expect(PhoneVideoBar.formattedTime(-5) == "0:00")
        #expect(PhoneVideoBar.formattedTime(.nan) == "0:00")
        #expect(PhoneVideoBar.formattedTime(.infinity) == "0:00")
    }

    // MARK: - 3. PhoneVideoPlayback: Keyframes, KVO-Beobachtung & MPNowPlayingSession-Cleanup

    @Test("PhoneVideoPlayback: 10 Keyframes, NowPlaying-Metadaten, KVO und removePlayer-Cleanup")
    @MainActor
    func videoPlaybackNowPlayingCleanupAndKeyframes() async throws {
        let folder = try Self.makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movURL = folder.appendingPathComponent("clip.mov")
        try await Self.writeSyntheticVideo(to: movURL, metadataTime: nil, durationSeconds: 2.0)

        let playback = PhoneVideoPlayback()
        defer { playback.end() }

        let avAsset = AVURLAsset(url: movURL)
        let item = AVPlayerItem(asset: avAsset)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false

        playback.nameForNowPlaying("Hamburg Hafen", itemID: "clip-1")
        playback.dateForNowPlaying("24. November 2026 18:44", itemID: "clip-1")
        playback.pictureForNowPlaying(Self.makeTestCGImage(), itemID: "clip-1")
        playback.attach(player, itemID: "clip-1")

        #expect(playback.itemID == "clip-1")
        #expect(playback.hasActiveNowPlayingSession)

        // 10 Keyframes über AVAssetImageGenerator und Dauer über KVO (observed.duration)
        let gotFrames = await Self.waitUntil(timeoutSeconds: 5.0) {
            playback.frames.count == PhoneVideoPlayback.frameCount && playback.duration > 0
        }
        #expect(gotFrames)
        #expect(playback.frames.count == 10)
        #expect(playback.cachedKeyframeItemIDs == ["clip-1"])

        let info = try #require(playback.lastNowPlayingInfo)
        #expect(info[MPMediaItemPropertyTitle] as? String == "Hamburg Hafen")
        #expect(info[MPMediaItemPropertyArtist] as? String == "24. November 2026 18:44")
        #expect((info[MPMediaItemPropertyPlaybackDuration] as? Double ?? 0) > 0)
        #expect(info[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)

        // KVO auf timeControlStatus ohne .publisher(for:).values
        player.play()
        let becamePlaying = await Self.waitUntil { playback.isPlaying }
        #expect(becamePlaying)
        player.pause()
        let becamePaused = await Self.waitUntil { !playback.isPlaying }
        #expect(becamePaused)

        // Scrubbing pausiert und stellt Zustand sauber wieder her
        playback.beginScrub()
        #expect(playback.scrubbing != nil)
        playback.scrub(to: 1.0)
        #expect(playback.scrubbing == 1.0)
        playback.endScrub()
        #expect(playback.scrubbing == nil)
        #expect(playback.elapsed == 1.0)

        // PFLICHT: nowPlayingSession.removePlayer(player) beim Freigeben aufrufen
        playback.detach(itemID: "clip-1")
        #expect(!playback.hasActiveNowPlayingSession)
        #expect(playback.removedNowPlayingPlayersCount == 1)
        #expect(playback.itemID == nil)
        #expect(playback.lastNowPlayingInfo == nil)
        #expect(playback.frames.isEmpty)

        // Zweites Attach auf "clip-1" bedient sich sofort aus dem 8-Video-LRU-Cache
        let player2 = AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: movURL)))
        playback.attach(player2, itemID: "clip-1")
        #expect(playback.frames.count == 10)
        playback.end()
        #expect(playback.removedNowPlayingPlayersCount == 2)
    }

    // MARK: - 4. PhoneLivePhotoController: State Machine, Auth-Header & Timing

    @Test("Live Photo: Grid-Öffnung still, Bearer-Auth-Request und .encodedPixels/.resizeAspect")
    @MainActor
    func livePhotoOpenStaysStillAndSupportsBearerAuth() async throws {
        let folder = try Self.makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movURL = folder.appendingPathComponent("open.mov")
        try await Self.writeSyntheticVideo(to: movURL)

        let (defaults, suiteName) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Bearer-Auth-Support über apiClient.authHeaders
        let bearerClient = ImmichAPIClient(
            baseURL: URL(string: "https://immich.example")!,
            apiKey: "",
            sessionToken: "bearer-live-token"
        )
        let req = PhoneLivePhotoController.motionRequest(videoId: "motion-99", apiClient: bearerClient)
        #expect(req.url?.path() == "/api/assets/motion-99/original")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer bearer-live-token")
        #expect(req.value(forHTTPHeaderField: "x-api-key") == nil)

        let motion = await LiveMotions.marks(in: movURL)
        let controller = PhoneLivePhotoController(
            defaults: defaults,
            reduceMotion: { false },
            loadMotion: { _ in motion }
        )
        defer { controller.release() }

        #expect(controller.playerLayer.videoGravity == .resizeAspect)
        controller.arrive(assetId: "photo-1", livePhotoVideoId: "motion-1", isStep: false)

        let ready = await Self.waitUntil { controller.isMotionReady }
        #expect(ready)
        #expect(controller.playbackState == .idle)
        #expect(!controller.isLayerVisible)
        #expect(controller.playerLayer.opacity == 0)
        #expect(controller.playerLayer.player?.currentItem?.videoApertureMode == .encodedPixels)
    }

    @Test("Live Photo: Wischen startet 0,6s-Glimpse mit Ease und spult erst nach 0,25s Fade-Out zurück")
    @MainActor
    func livePhotoStepGlimpseAndPostFadeRewind() async throws {
        let folder = try Self.makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movURL = folder.appendingPathComponent("step.mov")
        try await Self.writeSyntheticVideo(
            to: movURL,
            metadataTime: CMTime(seconds: 0.75, preferredTimescale: 600),
            durationSeconds: 1.1
        )

        let (defaults, suiteName) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let motion = await LiveMotions.marks(in: movURL)
        let controller = PhoneLivePhotoController(
            defaults: defaults,
            reduceMotion: { false },
            glimpseGrace: 5.0,
            loadMotion: { _ in motion }
        )
        defer { controller.release() }

        controller.arrive(assetId: "photo-step", livePhotoVideoId: "motion-step", isStep: true)

        let playingGlimpse = await Self.waitUntil { controller.playbackState == .playing(.glimpse) }
        #expect(playingGlimpse)
        #expect(controller.isLayerVisible)
        #expect(controller.playerLayer.opacity == 1)
        #expect(controller.lastPlaybackWasMuted == true)

        let settled = await Self.waitUntil(timeoutSeconds: 5.0) {
            controller.playbackState == .idle && !controller.isLayerVisible
        }
        #expect(settled)
        #expect(controller.lastStopSettlingDuration == LiveMotions.Timing.glimpseSettle)
        #expect(!controller.isPendingPostFadeRewind)
        #expect(controller.lastRequestedSeek?.reason == "cueGlimpse")
    }

    @Test("Live Photo: viewer.livePhotosStill und Reduce Motion sperren nur Glimpse, Full Play mit Ton bleibt aktiv")
    @MainActor
    func livePhotoStillPreferenceAndReduceMotion() async throws {
        let folder = try Self.makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movURL = folder.appendingPathComponent("full.mov")
        try await Self.writeSyntheticVideo(to: movURL)

        let (defaults, suiteName) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let motion = await LiveMotions.marks(in: movURL)
        defaults.set(true, forKey: PhoneLivePhotoController.stillDefaultsKey)

        // 1. Still-Schalter aktiv -> Wischen löst keinen Glimpse aus
        let stillController = PhoneLivePhotoController(
            defaults: defaults,
            reduceMotion: { false },
            loadMotion: { _ in motion }
        )
        defer { stillController.release() }
        stillController.arrive(assetId: "p1", livePhotoVideoId: "m1", isStep: true)
        #expect(stillController.playbackState == .idle)
        #expect(!stillController.shouldAutoGlimpse)

        // Umschalten persistiert in AppEnvironment/injected defaults und erzeugt Notice
        stillController.toggleStillPreference()
        #expect(defaults.bool(forKey: PhoneLivePhotoController.stillDefaultsKey) == false)
        #expect(stillController.liveNotice?.autoPlayEnabled == true)

        // 2. Reduce Motion aktiv -> kein Auto-Glimpse, aber explizites Full Play mit Ton funktioniert!
        let reduceController = PhoneLivePhotoController(
            defaults: defaults,
            reduceMotion: { true },
            loadMotion: { _ in motion }
        )
        defer { reduceController.release() }
        reduceController.arrive(assetId: "p2", livePhotoVideoId: "m2", isStep: true)
        #expect(reduceController.playbackState == .idle)
        #expect(!reduceController.shouldAutoGlimpse)

        reduceController.playWhole()
        let startedWhole = await Self.waitUntil { reduceController.playbackState == .playing(.whole) }
        #expect(startedWhole)
        #expect(reduceController.lastPlaybackWasMuted == false)
        #expect(reduceController.lastPlaybackVolume == 1.0)

        reduceController.stopWhole()
        #expect(reduceController.lastStopSettlingDuration == LiveMotions.Timing.settle)
        reduceController.completePendingFadeOut()
        #expect(reduceController.playbackState == .idle)
        #expect(!reduceController.isPendingPostFadeRewind)
    }

    @Test("Live Photo: Verspäteter Clip nach glimpseGrace (0.1s) und Nachbar-Prefetch index ± 1")
    @MainActor
    func livePhotoGraceAndNeighborPrefetch() async throws {
        let folder = try Self.makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movURL = folder.appendingPathComponent("grace.mov")
        try await Self.writeSyntheticVideo(to: movURL)
        let motion = await LiveMotions.marks(in: movURL)

        let (defaults, suiteName) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class ContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CheckedContinuation<LiveMotions.Motion, Error>?
            var isSet: Bool { lock.withLock { value != nil } }
            func set(_ cont: CheckedContinuation<LiveMotions.Motion, Error>) {
                lock.withLock { value = cont }
            }
            func resume(returning motion: LiveMotions.Motion) {
                let cont: CheckedContinuation<LiveMotions.Motion, Error>? = lock.withLock {
                    let current = value
                    value = nil
                    return current
                }
                cont?.resume(returning: motion)
            }
        }

        var clock = Date(timeIntervalSince1970: 2_000)
        let continuationBox = ContinuationBox()

        let controller = PhoneLivePhotoController(
            defaults: defaults,
            reduceMotion: { false },
            now: { clock },
            glimpseGrace: 0.1,
            loadMotion: { _ in
                try await withCheckedThrowingContinuation { cont in
                    continuationBox.set(cont)
                }
            }
        )
        defer { controller.release() }

        controller.arrive(assetId: "p-late", livePhotoVideoId: "m-late", isStep: true)
        let waiting = await Self.waitUntil { continuationBox.isSet }
        #expect(waiting)

        clock = clock.addingTimeInterval(0.25)
        continuationBox.resume(returning: motion)

        let ready = await Self.waitUntil { controller.isMotionReady }
        #expect(ready)
        #expect(controller.didSkipLateGlimpse)
        #expect(controller.playbackState == .idle)

        // Nachbar-Prefetch (index ± 1), Videos werden übersprungen
        let entries = [
            PhoneAlbumGridEintrag(id: "a0"),
            PhoneAlbumGridEintrag(id: "a1"),
            PhoneAlbumGridEintrag(id: "a2", isVideo: true),
            PhoneAlbumGridEintrag(id: "a3")
        ]
        let videoMap = ["a0": "mv0", "a1": "mv1", "a2": "ignored-video", "a3": "mv3"]
        let neighborIDs = PhoneLivePhotoController.neighborVideoIDs(around: 1, entries: entries, videoIDByAssetID: videoMap)
        #expect(neighborIDs == ["mv0"])

        let prefetchController = PhoneLivePhotoController(
            defaults: defaults,
            reduceMotion: { false },
            loadMotion: { _ in motion }
        )
        prefetchController.prefetchNeighbors(videoIDs: ["mv0", "mv3"])
        let prefetched = await Self.waitUntil { prefetchController.prefetchedVideoIDs == Set(["mv0", "mv3"]) }
        #expect(prefetched)
        prefetchController.release()
        #expect(prefetchController.prefetchedVideoIDs.isEmpty)
    }

    // MARK: - 5. PageDismissPull, SharedLinkURL & PhoneAssetView Callbacks

    @Test("PageDismissPull skaliert bis 0,65x, sperrt bei Scale > 1 und erkennt Pinch < 0,8x")
    func pageDismissPullMath() {
        #expect(PageDismissPull.dragScale(for: .zero, containerHeight: 800) == 1.0)
        #expect(abs(PageDismissPull.dragScale(for: CGSize(width: 0, height: 400), containerHeight: 800) - 0.65) < 0.0001)
        #expect(abs(PageDismissPull.dragScale(for: CGSize(width: 0, height: 900), containerHeight: 800) - 0.65) < 0.0001)

        #expect(PageDismissPull.backdropOpacity(drag: nil, pinchScale: nil, containerHeight: 800) == 1.0)
        #expect(PageDismissPull.backdropOpacity(drag: CGSize(width: 0, height: 280), pinchScale: nil, containerHeight: 800) == 0.0)
        #expect(PageDismissPull.backdropOpacity(drag: nil, pinchScale: 0.75, containerHeight: 800) == 0.5)

        // Zoomed-In-Foto (scale > 1) darf Drag-Down nicht abfangen
        #expect(!PageDismissPull.shouldStartPull(translation: CGSize(width: 0, height: 40), isZoomed: true, isScrubbing: false))
        #expect(!PageDismissPull.shouldStartPull(translation: CGSize(width: 0, height: 40), isZoomed: false, isScrubbing: true))
        #expect(!PageDismissPull.shouldStartPull(translation: CGSize(width: 40, height: 15), isZoomed: false, isScrubbing: false))
        #expect(PageDismissPull.shouldStartPull(translation: CGSize(width: 5, height: 30), isZoomed: false, isScrubbing: false))

        // Pinch-Out-Schwelle < 0,8x
        #expect(PageDismissPull.shouldDismissOnPinchEnd(scale: 0.79))
        #expect(!PageDismissPull.shouldDismissOnPinchEnd(scale: 0.80))
        #expect(!PageDismissPull.shouldDismissOnPinchEnd(scale: 0.95))

        // Drag-End-Schwellen
        #expect(PageDismissPull.shouldDismissOnDragEnd(translation: CGSize(width: 0, height: 95), velocity: .zero))
        #expect(PageDismissPull.shouldDismissOnDragEnd(translation: CGSize(width: 0, height: 20), velocity: CGSize(width: 0, height: 650)))
        #expect(!PageDismissPull.shouldDismissOnDragEnd(translation: CGSize(width: 0, height: 40), velocity: CGSize(width: 0, height: 100)))
    }

    @Test("PhoneSharedLinkURL baut Slug- und Key-URLs korrekt")
    func sharedLinkURLFormatting() {
        let base = URL(string: "https://immich.example/")!
        let slugLink = SharedLinkInfo(id: "l1", key: "abc123", type: "INDIVIDUAL", slug: "sommer-2026")
        let keyLink = SharedLinkInfo(id: "l2", key: "xyz789", type: "INDIVIDUAL", slug: nil)

        #expect(PhoneSharedLinkURL.urlString(for: slugLink, baseURL: base) == "https://immich.example/s/sommer-2026")
        #expect(PhoneSharedLinkURL.urlString(for: keyLink, baseURL: base) == "https://immich.example/share/xyz789")
    }

    @Test("PhoneAssetView erhält Rückwärtskompatibilität und liefert onRequestDismiss & onCurrentAssetChanged")
    @MainActor
    func assetViewCallbacksAndBackwardsCompatibility() {
        let entries = [
            PhoneAlbumGridEintrag(id: "asset-a"),
            PhoneAlbumGridEintrag(id: "asset-b", isVideo: true, duration: "00:00:12.000", isFavorite: true)
        ]

        // Rückwärtskompatible 4-Parameter-Signatur (`PhoneZuletztView` / `PhoneAlbumDetailView`)
        let legacyView = PhoneAssetView(
            eintraege: entries,
            start: 0,
            onGeloescht: { _ in },
            onFavoritGeaendert: { _, _ in }
        )
        #expect(legacyView.onRequestDismiss == nil)
        #expect(legacyView.onCurrentAssetChanged == nil)

        // Erweiterte Signatur mit `onRequestDismiss` + `onCurrentAssetChanged`
        var dismissed = false
        var reportedAssetIDs: [String] = []
        let hostedView = PhoneAssetView(
            eintraege: entries,
            start: 1,
            onGeloescht: { _ in },
            onFavoritGeaendert: { _, _ in },
            onRequestDismiss: { dismissed = true },
            onCurrentAssetChanged: { id in reportedAssetIDs.append(id) }
        )
        hostedView.onCurrentAssetChanged?("asset-b")
        hostedView.onRequestDismiss?()
        #expect(reportedAssetIDs == ["asset-b"])
        #expect(dismissed)
    }

    @Test("PhoneZoomVideoContainerView rendert AVPlayerLayer zoombar und gibt Player beim Detach frei")
    @MainActor
    func zoomableVideoLayerSetupAndDetach() {
        let player = AVPlayer()
        let container = PhoneZoomVideoContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        container.configure(player: player, poster: nil)
        container.layoutIfNeeded()

        #expect(container.scrollView.minimumZoomScale == 0.5)
        #expect(container.scrollView.maximumZoomScale == PhoneZoomVideoContainerView.maximumZoom)
        #expect(container.videoView.spielerEbene.videoGravity == .resizeAspect)
        #expect(container.videoView.spielerEbene.player === player)

        container.detachPlayer()
        #expect(container.videoView.spielerEbene.player == nil)
    }

    @Test("PhoneLivePhotoOverlay.LiveLayerHostView leitet Treffer durch und löst Layer beim Abbau")
    @MainActor
    func livePhotoOverlayHostViewHitTestAndDetach() {
        let controller = PhoneLivePhotoController(reduceMotion: { false })
        defer { controller.release() }

        let host = PhoneLivePhotoOverlay.LiveLayerHostView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        host.attach(playerLayer: controller.playerLayer)
        host.layoutIfNeeded()

        #expect(controller.playerLayer.superlayer === host.layer)
        #expect(controller.playerLayer.frame == host.bounds)
        #expect(host.hitTest(CGPoint(x: 50, y: 50), with: nil) == nil)

        host.detach()
        #expect(controller.playerLayer.superlayer == nil)
    }

    @Test("Promise-Share öffnet ohne Vorab-Download und bietet Link-Aktionen an")
    @MainActor
    func promiseShareZeroPreDownloadAndLinkActivities() {
        ViewerUpgradeMockURLProtocol.reset()
        defer { ViewerUpgradeMockURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ViewerUpgradeMockURLProtocol.self]
        let client = ImmichAPIClient(
            baseURL: URL(string: "https://immich.example")!,
            apiKey: "key",
            sessionConfiguration: config
        )
        let item = PhonePromiseShareItem(id: "asset-1", isVideo: false, originalFileName: "IMG_1234.HEIC")
        let content = PhonePromiseShareContent(
            items: [item],
            apiClient: client,
            pipeline: nil,
            modelContainer: nil,
            onCreateLink: { _ in },
            onAddToLink: { _ in }
        )
        #expect(content.offersLinks)

        let controller = PhonePromiseShareController.make(content)
        #expect(ViewerUpgradeMockURLProtocol.recordedRequests.isEmpty)

        let createActivity = PhonePromiseLinkActivity(kind: .create) {}
        let addActivity = PhonePromiseLinkActivity(kind: .add) {}
        #expect(PhonePromiseLinkActivity.isOwn(createActivity.activityType))
        #expect(PhonePromiseLinkActivity.isOwn(addActivity.activityType))
        #expect(createActivity.activityTitle?.isEmpty == false)
        #expect(addActivity.activityTitle?.isEmpty == false)
        #expect(controller.onClose == nil)

        let linkBlatt = PhoneTeilenBlatt(url: URL(string: "https://immich.example/s/test")!)
        #expect(linkBlatt.url?.path() == "/s/test")
    }

    // MARK: - 5. Zoom-Mathematik, UIKit-Container & Batch-Upsert

    @Test("PhoneViewerZoomMath erlaubt Pull-Down nur bei 1×, nicht gezoomt/scrubbend/horizontal/hoch")
    func zoomMathDismissPanThreshold() {
        #expect(!PhoneViewerZoomMath.shouldBeginDismissPan(velocity: CGPoint(x: 350, y: 40), isZoomed: false, isScrubbing: false))
        #expect(!PhoneViewerZoomMath.shouldBeginDismissPan(velocity: CGPoint(x: 0, y: -250), isZoomed: false, isScrubbing: false))
        #expect(!PhoneViewerZoomMath.shouldBeginDismissPan(velocity: CGPoint(x: 0, y: 400), isZoomed: true, isScrubbing: false))
        #expect(!PhoneViewerZoomMath.shouldBeginDismissPan(velocity: CGPoint(x: 0, y: 400), isZoomed: false, isScrubbing: true))
        #expect(PhoneViewerZoomMath.shouldBeginDismissPan(velocity: CGPoint(x: 40, y: 320), isZoomed: false, isScrubbing: false))
    }

    @Test("Double-Tap-Zoom zentriert auf den Tipp-Punkt statt pauschal auf die Bildmitte")
    func doubleTapZoomRectUsesTapLocation() {
        // Hochkant-/füllendes Bild (390x600 in 390x844): maxZoom-Faktor füllt nicht beide Achsen komplett,
        // sodass X und Y Richtung Tipp-Ecke wandern.
        let fitted = CGSize(width: 390, height: 600)
        let viewport = CGSize(width: 390, height: 844)

        let topLeftRect = PhoneViewerZoomMath.doubleTapZoomRect(
            tapPoint: CGPoint(x: 30, y: 40),
            fittedSize: fitted,
            viewportSize: viewport,
            maxZoom: 8
        )
        let bottomRightRect = PhoneViewerZoomMath.doubleTapZoomRect(
            tapPoint: CGPoint(x: 360, y: 560),
            fittedSize: fitted,
            viewportSize: viewport,
            maxZoom: 8
        )

        #expect(topLeftRect.minX >= 0 && topLeftRect.minY >= 0)
        #expect(topLeftRect.maxX <= fitted.width + 0.01 && topLeftRect.maxY <= fitted.height + 0.01)
        #expect(topLeftRect.midX < fitted.width * 0.4)
        #expect(bottomRightRect.midX > fitted.width * 0.6)
        #expect(topLeftRect.midY < fitted.height * 0.45)
        #expect(bottomRightRect.midY > fitted.height * 0.55)
    }

    @Test("PhoneZoomFotoContainerView setzt zoomScale bei Asset- oder Seitenwechsel zurück")
    @MainActor
    func zoomFotoContainerResetsOnPageChange() {
        let controller = PhoneLivePhotoController(reduceMotion: { false })
        defer { controller.release() }

        let image = UIImage(cgImage: Self.makeTestCGImage(width: 400, height: 300))
        var zoomStates: [Bool] = []
        let representable = PhoneZoombareFotoflaeche(
            assetId: "a1",
            image: image,
            isCurrentPage: true,
            liveController: controller,
            onZoomChanged: { zoomStates.append($0) }
        )
        let coordinator = representable.makeCoordinator()
        let container = PhoneZoomFotoContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        container.coordinator = coordinator
        container.configure(assetId: "a1", image: image, isCurrentPage: true, liveController: controller)
        container.layoutIfNeeded()

        container.scrollView.setZoomScale(2.5, animated: false)
        #expect(container.scrollView.zoomScale > 2.0)
        #expect(zoomStates.last == true)

        container.configure(assetId: "a1", image: image, isCurrentPage: false, liveController: controller)
        #expect(container.scrollView.zoomScale == 1.0)
        #expect(!container.scrollView.alwaysBounceHorizontal)
        #expect(!container.scrollView.alwaysBounceVertical)
        #expect(zoomStates.last == false)
    }

    @Test("OfflineDownloadManager.upsertCachedAssets fügt gebündelt ein, aktualisiert und entdoppelt")
    @MainActor
    func batchUpsertCachedAssets() throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: ImmichMacMigrationPlan.currentSchema),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let ctx = ModelContext(container)

        let existing = CachedAsset(from: Asset(
            id: "a1",
            type: .image,
            originalFileName: "old.jpg",
            fileCreatedAt: "2026-01-01T10:00:00.000Z",
            fileModifiedAt: "2026-01-01T10:00:00.000Z",
            isFavorite: false
        ))
        ctx.insert(existing)
        try ctx.save()

        let batch = [
            Asset(
                id: "a1",
                type: .image,
                originalFileName: "old.jpg",
                fileCreatedAt: "2026-01-01T10:00:00.000Z",
                fileModifiedAt: "2026-01-02T10:00:00.000Z",
                isFavorite: true
            ),
            Asset(
                id: "a2",
                type: .image,
                originalFileName: "neu.jpg",
                fileCreatedAt: "2026-01-03T10:00:00.000Z",
                fileModifiedAt: "2026-01-03T10:00:00.000Z",
                isFavorite: false
            ),
            Asset(
                id: "a2",
                type: .image,
                originalFileName: "neu.jpg",
                fileCreatedAt: "2026-01-03T10:00:00.000Z",
                fileModifiedAt: "2026-01-03T10:00:00.000Z",
                isFavorite: true
            )
        ]

        OfflineDownloadManager.upsertCachedAssets(batch, in: ctx)
        try ctx.save()

        let fetched = try ctx.fetch(FetchDescriptor<CachedAsset>())
        #expect(fetched.count == 2)
        let byId = Dictionary(uniqueKeysWithValues: fetched.map { ($0.assetId, $0) })
        #expect(byId["a1"]?.isFavorite == true)
        #expect(byId["a2"]?.isFavorite == true)
    }

    @Test("OfflineDownloadManager.fetchCachedAssets lädt >500 IDs gebündelt und filtert Papierkorb")
    @MainActor
    func batchFetchCachedAssetsOver500AndTrashedFilter() throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: ImmichMacMigrationPlan.currentSchema),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let ctx = ModelContext(container)

        var ids: [String] = []
        for idx in 0..<650 {
            let id = "batch-\(idx)"
            ids.append(id)
            let item = CachedAsset(from: Asset(
                id: id,
                type: .image,
                originalFileName: "\(id).jpg",
                fileCreatedAt: "2026-02-01T10:00:00.000Z",
                fileModifiedAt: "2026-02-01T10:00:00.000Z",
                isFavorite: false,
                isTrashed: idx % 10 == 0
            ))
            ctx.insert(item)
        }
        try ctx.save()

        let allMatched = OfflineDownloadManager.fetchCachedAssets(ids: ids + ids, excludeTrashed: false, in: ctx)
        #expect(allMatched.count == 650)

        let activeOnly = OfflineDownloadManager.fetchCachedAssets(ids: ids, excludeTrashed: true, in: ctx)
        #expect(activeOnly.count == 585)
    }

    @Test("PhoneAssetInfo nutzt gecachte Formatierer konsistent über verschiedene Locales")
    func assetInfoCachedFormatterLocales() {
        let asset = Asset(
            id: "fmt-1",
            type: .image,
            originalFileName: "IMG_1.HEIC",
            fileCreatedAt: "2026-07-15T14:30:00.000Z",
            fileModifiedAt: "2026-07-15T14:30:00.000Z",
            localDateTime: "2026-07-15T14:30:00.000Z",
            isFavorite: false
        )
        let deInfo = PhoneAssetInfo(asset: asset, sprache: Locale(identifier: "de_DE"))
        let enInfo = PhoneAssetInfo(asset: asset, sprache: Locale(identifier: "en_US"))
        #expect(deInfo.datum?.contains("Juli") == true)
        #expect(deInfo.wochentag == "Mittwoch")
        #expect(enInfo.datum?.contains("July") == true)
        #expect(enInfo.wochentag == "Wednesday")
    }
}
