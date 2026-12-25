import AVFoundation
import CoreGraphics
import Testing
@testable import ImmichPhone

@Suite("PhoneVideoPlaybackState")
@MainActor
struct PhoneVideoPlaybackStateTests {

    private func makeCGImage() -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }

    @Test("detach mit veralteter itemID lässt einen neueren Player unangetastet")
    func detachStaleItemIDGuard() {
        let playback = PhoneVideoPlayback(cacheCapacity: 4, frameExtractor: { _ in [] })
        let oldPlayer = AVPlayer()
        let newPlayer = AVPlayer()

        playback.attach(oldPlayer, itemID: "old-id", enableNowPlaying: false)
        playback.attach(newPlayer, itemID: "new-id", enableNowPlaying: false)

        // Altes Aufräumen darf den aktiven Player nicht entfernen
        playback.detach(itemID: "old-id")
        #expect(playback.itemID == "new-id")
        playback.toggleMute()
        #expect(newPlayer.isMuted == true)
        #expect(oldPlayer.isMuted == false)

        playback.detach(itemID: "new-id")
        #expect(playback.itemID == nil)
    }

    @Test("NowPlaying-Metadaten einer alten itemID überschreiben nicht den aktiven Eintrag")
    func nowPlayingStaleItemIDGuard() {
        let playback = PhoneVideoPlayback(cacheCapacity: 4, frameExtractor: { _ in [] })
        let player = AVPlayer()
        let posterA = makeCGImage()
        let posterB = makeCGImage()

        playback.attach(player, itemID: "item-b", enableNowPlaying: false)
        playback.nameForNowPlaying("Aktuelles Video", itemID: "item-b")
        playback.dateForNowPlaying("25. Dez 2026", itemID: "item-b")
        playback.pictureForNowPlaying(posterB, itemID: "item-b")

        playback.nameForNowPlaying("Altes Video", itemID: "item-a")
        playback.dateForNowPlaying("01. Jan 2020", itemID: "item-a")
        playback.pictureForNowPlaying(posterA, itemID: "item-a")

        // Alle drei Setter speichern ihr Tupel mit itemID; wir prüfen, dass item-a nicht
        // die Anzeige des aktiven item-b in `lastNowPlayingInfo` verdrängt.
        #expect(playback.itemID == "item-b")
        #expect(playback.lastNowPlayingInfo == nil)
        playback.end()
    }

    @Test("toggleMute synchronisiert den AVPlayer-Zustand und den beobachtbaren Wert")
    func toggleMuteSync() {
        let playback = PhoneVideoPlayback(cacheCapacity: 4, frameExtractor: { _ in [] })
        let player = AVPlayer()
        playback.attach(player, itemID: "v1", enableNowPlaying: false)

        let initialMuted = player.isMuted
        playback.toggleMute()
        #expect(playback.isMuted == !initialMuted)
        #expect(player.isMuted == !initialMuted)

        playback.toggleMute()
        #expect(playback.isMuted == initialMuted)
        #expect(player.isMuted == initialMuted)
        playback.end()
    }

    @Test("beginScrub, scrub und endScrub klemmen Werte sauber und beenden Scrub-Modus")
    func scrubLifecycleAndClamping() {
        let playback = PhoneVideoPlayback(cacheCapacity: 4, frameExtractor: { _ in [] })
        let player = AVPlayer()
        playback.attach(player, itemID: "v-scrub", enableNowPlaying: false)

        playback.beginScrub()
        #expect(playback.scrubbing != nil)

        playback.scrub(to: -15)
        #expect(playback.scrubbing == 0)

        playback.scrub(to: 999)
        // Ohne geladene Dauer (duration == 0) klemmt max(duration, 0) auf 0
        #expect(playback.scrubbing == 0)

        playback.endScrub()
        #expect(playback.scrubbing == nil)
        #expect(playback.elapsed == 0)
        playback.end()
    }

    @Test("cacheFrames aktualisiert frames nur für das aktuell aktive Video")
    func cacheFramesActiveVsBackground() {
        let playback = PhoneVideoPlayback(cacheCapacity: 4, frameExtractor: { _ in [] })
        let player = AVPlayer()
        let img = makeCGImage()

        playback.attach(player, itemID: "active", enableNowPlaying: false)
        playback.cacheFrames([img], for: "other")
        #expect(playback.frames.isEmpty)

        playback.cacheFrames([img, img], for: "active")
        #expect(playback.frames.count == 2)
        playback.end()
    }
}
