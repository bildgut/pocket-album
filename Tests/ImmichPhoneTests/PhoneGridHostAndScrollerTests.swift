import CoreGraphics
import Foundation
import Testing
import UIKit
@testable import ImmichPhone

@Suite("PhoneGridHostAndScroller")
struct PhoneGridHostAndScrollerTests {

    private static func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "PhoneGridHostAndScrollerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    // MARK: - PhoneRasterSpalten Pinch & Persistenz

    @Test("iPhone-Spaltenbereich liegt bei 2...7 mit Default 3")
    func iPhoneSpaltenGrenzenUndDefault() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PhoneRasterSpalten.columnsRange(isPad: false) == 2...7)
        #expect(PhoneRasterSpalten.defaultColumns(isPad: false) == 3)
        #expect(PhoneRasterSpalten.savedColumns(isPad: false, defaults: defaults) == 3)

        #expect(PhoneRasterSpalten.clampedColumns(0, isPad: false) == 2)
        #expect(PhoneRasterSpalten.clampedColumns(1, isPad: false) == 2)
        #expect(PhoneRasterSpalten.clampedColumns(5, isPad: false) == 5)
        #expect(PhoneRasterSpalten.clampedColumns(12, isPad: false) == 7)
    }

    @Test("iPad-Spaltenbereich liegt bei 3...11 mit Default 5")
    func iPadSpaltenGrenzenUndDefault() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PhoneRasterSpalten.columnsRange(isPad: true) == 3...11)
        #expect(PhoneRasterSpalten.defaultColumns(isPad: true) == 5)
        #expect(PhoneRasterSpalten.savedColumns(isPad: true, defaults: defaults) == 5)

        #expect(PhoneRasterSpalten.clampedColumns(2, isPad: true) == 3)
        #expect(PhoneRasterSpalten.clampedColumns(8, isPad: true) == 8)
        #expect(PhoneRasterSpalten.clampedColumns(15, isPad: true) == 11)
    }

    @Test("Spaltenzahl wird geklemmt unter phone.gridColumns persistiert")
    func spaltenPersistenzUeberSchluessel() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let saved = PhoneRasterSpalten.saveColumns(9, isPad: false, defaults: defaults)
        #expect(saved == 7)
        #expect(defaults.integer(forKey: PhoneRasterSpalten.columnsStorageKey) == 7)
        #expect(PhoneRasterSpalten.savedColumns(isPad: false, defaults: defaults) == 7)

        let savedPad = PhoneRasterSpalten.saveColumns(11, isPad: true, defaults: defaults)
        #expect(savedPad == 11)
        #expect(PhoneRasterSpalten.savedColumns(isPad: true, defaults: defaults) == 11)
    }

    // MARK: - PhoneGridPinchModel

    @Test("Pinch nach innen erhöht Spalten, nach außen verringert sie samt Settle")
    @MainActor
    func pinchUebergaengeUndSettle() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var clock: TimeInterval = 100
        let model = PhoneGridPinchModel(
            isPad: false,
            defaults: defaults,
            usesDisplayLink: false,
            now: { clock }
        )
        model.updateViewport(width: 393, height: 852)
        #expect(model.columns == 3)

        // Zusammenkneifen -> mehr Spalten (3 -> 4)
        model.handlePinchChanged(scale: 1.0, location: CGPoint(x: 196, y: 400), time: clock)
        clock += 0.04
        model.handlePinchChanged(scale: 0.78, location: CGPoint(x: 196, y: 400), time: clock)
        #expect(model.transition?.fromLevel == 3)
        #expect(model.transition?.toLevel == 4)

        model.handlePinchEnded(cancelled: false, velocity: -1.5, time: clock)
        var done = false
        for step in 1...60 {
            done = model.stepSettle(at: clock + Double(step) * 0.016)
            if done { break }
        }
        #expect(done)
        #expect(model.columns == 4)
        #expect(PhoneRasterSpalten.savedColumns(isPad: false, defaults: defaults) == 4)

        // Abbrechen fällt zurück auf die aktuelle Spaltenzahl
        clock += 1.0
        model.handlePinchChanged(scale: 1.0, location: CGPoint(x: 196, y: 400), time: clock)
        clock += 0.04
        model.handlePinchChanged(scale: 1.12, location: CGPoint(x: 196, y: 400), time: clock)
        model.handlePinchEnded(cancelled: true, velocity: 0, time: clock)
        for step in 1...60 {
            if model.stepSettle(at: clock + Double(step) * 0.016) { break }
        }
        #expect(model.columns == 4)
    }

    @Test("Pinch beachtet untere und obere Spaltengrenzen")
    @MainActor
    func pinchGrenzenAufIPhone() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = PhoneGridPinchModel(isPad: false, defaults: defaults, usesDisplayLink: false)
        model.updateViewport(width: 393, height: 852)

        model.setColumns(2)
        model.handlePinchChanged(scale: 1.5, location: CGPoint(x: 196, y: 400), time: 1)
        #expect(model.transition == nil)
        #expect(model.visualScale > 1.0)
        #expect(model.columns == 2)
        model.handlePinchEnded(cancelled: false, velocity: 0, time: 1.1)

        model.setColumns(7)
        model.handlePinchChanged(scale: 0.5, location: CGPoint(x: 196, y: 400), time: 2)
        #expect(model.transition == nil)
        #expect(model.visualScale < 1.0)
        #expect(model.columns == 7)
    }

    // MARK: - PhoneDateScroller Metrics & Rail

    @Test("Scrub-Geschwindigkeitsstufen 1.0 / 0.5 / 0.25 bei 60 pt und 120 pt")
    func dateScrollerGeschwindigkeitsstufen() {
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: -10) == 1.0)
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: 0) == 1.0)
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: 60) == 1.0)
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: 60.1) == 0.5)
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: 120) == 0.5)
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: 120.1) == 0.25)
        #expect(PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: 240) == 0.25)
    }

    @Test("4-Bildschirmhöhen-Schwellwert blendet zu kurze Listen aus")
    func dateScrollerVierBildschirmhoehen() {
        #expect(!PhoneDateScrollerMetrics.meetsContentThreshold(contentHeight: 3200, viewportHeight: 800))
        #expect(PhoneDateScrollerMetrics.meetsContentThreshold(contentHeight: 3201, viewportHeight: 800))
        #expect(!PhoneDateScrollerMetrics.meetsContentThreshold(contentHeight: 5000, viewportHeight: 0))
    }

    @Test("grid.showsDateScroller ist standardmäßig aktiv und deaktivierbar")
    func dateScrollerGlobalerSchalter() {
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PhoneDateScrollerMetrics.isEnabled(defaults: defaults))
        defaults.set(false, forKey: PhoneDateScrollerMetrics.showsDateScrollerKey)
        #expect(!PhoneDateScrollerMetrics.isEnabled(defaults: defaults))
    }

    @Test("PhoneDateScrollerModel nutzt Asset-ID als Sprungziel und ignoriert Nicht-Datums-Buckets")
    @MainActor
    func dateScrollerRailUndSprungziele() {
        let model = PhoneDateScrollerModel()
        let sections = [
            PhoneDateScrollerSection(
                id: "2026-06-15",
                bucket: "2026-06-15",
                assetIds: (0..<30).map { "asset-jun-\($0)" }
            ),
            PhoneDateScrollerSection(
                id: "2025-12-01",
                bucket: "2025-12-01",
                assetIds: (0..<30).map { "asset-dec-\($0)" }
            )
        ]

        // 20 Zeilen * 130 pt > 2000 pt (4 * 500 pt) -> sichtbar
        let rail = model.rail(
            sections: sections,
            columns: 3,
            rowHeight: 130,
            headerHeight: 28,
            viewportHeight: 500,
            flows: false,
            enabled: true
        )
        #expect(rail != nil)

        if let rail {
            let endTarget = model.target(for: 1.0, in: rail, sections: sections, columns: 3)
            #expect(endTarget?.tileId.hasPrefix("asset-dec-") == true)

            let stepped = model.stepMonth(direction: 1, in: rail, sections: sections, from: 0.0)
            #expect(stepped != nil)
            if let stepped {
                let steppedTarget = model.target(for: stepped, in: rail, sections: sections, columns: 3)
                #expect(steppedTarget?.tileId == "asset-dec-0")
            }
        }

        // Zu kurzer Inhalt bleibt ausgeblendet
        let tooShort = model.rail(
            sections: sections,
            columns: 3,
            rowHeight: 130,
            headerHeight: 28,
            viewportHeight: 2000,
            flows: false,
            enabled: true
        )
        #expect(tooShort == nil)

        // Smart-Search-Bucket („bildsuche“) erzeugt keinen Scroller
        let smartSearch = [
            PhoneDateScrollerSection(id: "bildsuche", bucket: "bildsuche", assetIds: ["x1", "x2"])
        ]
        #expect(
            model.rail(
                sections: smartSearch,
                columns: 3,
                rowHeight: 130,
                headerHeight: 28,
                viewportHeight: 10,
                flows: false,
                enabled: true
            ) == nil
        )
    }

    @Test("Album-Sektionen gruppieren nur monoton datierte Alben nach Monat")
    func albumSektionenGruppierung() {
        let ordered = [
            (id: "a1", dateString: Optional("2026-05-12T10:00:00Z")),
            (id: "a2", dateString: Optional("2026-05-03T10:00:00Z")),
            (id: "a3", dateString: Optional("2026-04-20T10:00:00Z"))
        ]
        let sections = PhoneDateScrollerMetrics.albumSections(from: ordered)
        #expect(sections.count == 2)
        #expect(sections[0].assetIds == ["a1", "a2"])
        #expect(sections[1].assetIds == ["a3"])

        let mixed = [
            (id: "a1", dateString: Optional("2026-05-12T10:00:00Z")),
            (id: "a2", dateString: Optional("2026-04-03T10:00:00Z")),
            (id: "a3", dateString: Optional("2026-05-01T10:00:00Z"))
        ]
        #expect(PhoneDateScrollerMetrics.albumSections(from: mixed).isEmpty)
    }

    // MARK: - PhoneViewerZoomSources & PhoneViewerHost

    @Test("ZoomSources meldet Kachel-Frames nach Asset-ID mit Token-Schutz")
    @MainActor
    func zoomSourcesRegistrierungUndSichtbarkeit() {
        let sources = PhoneViewerZoomSources()
        let hostBounds = CGRect(x: 0, y: 0, width: 393, height: 852)

        let tokenA1 = UUID()
        let tokenA2 = UUID()
        let frameVisible = CGRect(x: 10, y: 120, width: 120, height: 120)
        let frameNewer = CGRect(x: 140, y: 120, width: 120, height: 120)
        let frameOffscreen = CGRect(x: 10, y: 1200, width: 120, height: 120)

        sources.register(assetId: "asset-a", frame: frameVisible, token: tokenA1)
        sources.register(assetId: "asset-a", frame: frameNewer, token: tokenA2)
        // Veraltetes onDisappear mit tokenA1 darf neuere Registrierung nicht löschen
        sources.unregister(assetId: "asset-a", token: tokenA1)
        #expect(sources.visibleFrame(for: "asset-a", in: hostBounds) == frameNewer)

        sources.register(assetId: "asset-offscreen", frame: frameOffscreen)
        #expect(sources.frame(for: "asset-offscreen") == frameOffscreen)
        #expect(sources.visibleFrame(for: "asset-offscreen", in: hostBounds) == nil)
    }

    @Test("PhoneViewerHost aktualisiert aktuelles Asset, gibt Hit-Testing sofort frei und nutzt Fade-Fallback offscreen")
    @MainActor
    func viewerHostDismissUndOffscreenFallback() {
        let host = PhoneViewerHost()
        let hostBounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        host.updateHostBounds(hostBounds)
        host.imageLookup = { _, _, _ in nil }

        let zoomSources = PhoneViewerZoomSources()
        let visibleRect = CGRect(x: 0, y: 200, width: 129, height: 129)
        zoomSources.register(assetId: "img-1", frame: visibleRect)
        zoomSources.register(assetId: "img-off", frame: CGRect(x: 0, y: 1600, width: 129, height: 129))

        let entries = [
            PhoneAlbumGridEintrag(id: "img-1"),
            PhoneAlbumGridEintrag(id: "img-off")
        ]

        host.open(eintraege: entries, startIndex: 0, zoomSources: zoomSources)
        #expect(host.activeSession != nil)
        #expect(host.isHitTestingBlocked)

        // Wischen auf img-off (offscreen) -> Fade-Fallback + sofortiges Hit-Testing-Ende beim Schließen
        host.updateCurrentAsset(id: "img-off")
        #expect(host.activeSession?.currentAssetId == "img-off")

        host.requestDismiss()
        #expect(!host.isHitTestingBlocked)
        #expect(host.lastDismissTransition == .fadeFallback(assetId: "img-off"))

        // Schnelles erneutes Öffnen über img-1 während altes Dismiss läuft -> Rückflug auf Kachel
        zoomSources.register(assetId: "img-2", frame: CGRect(x: 132, y: 200, width: 129, height: 129))
        host.open(
            eintraege: [PhoneAlbumGridEintrag(id: "img-1"), PhoneAlbumGridEintrag(id: "img-2")],
            startIndex: 0,
            zoomSources: zoomSources
        )
        #expect(host.isHitTestingBlocked)
        host.updateCurrentAsset(id: "img-2")
        host.requestDismiss()
        #expect(!host.isHitTestingBlocked)
        #expect(
            host.lastDismissTransition == .flightToTile(
                assetId: "img-2",
                targetFrame: CGRect(x: 132, y: 200, width: 129, height: 129)
            )
        )
    }

    @Test("PhoneDateScrollerModel respektiert sectionsRevision-Cache und monthTitle bleibt konsistent")
    @MainActor
    func dateScrollerRevisionUndMonthTitleCache() {
        let model = PhoneDateScrollerModel()
        let sectionsV1 = [
            PhoneDateScrollerSection(id: "2026-08-10", bucket: "2026-08-10", assetIds: (0..<50).map { "a-\($0)" })
        ]
        let sectionsV2 = [
            PhoneDateScrollerSection(id: "2026-08-10", bucket: "2026-08-10", assetIds: (0..<50).map { "a-\($0)" }),
            PhoneDateScrollerSection(id: "2025-01-01", bucket: "2025-01-01", assetIds: (0..<50).map { "b-\($0)" })
        ]

        let rail1 = model.rail(
            sections: sectionsV1,
            sectionsRevision: 1,
            columns: 3,
            rowHeight: 130,
            headerHeight: 28,
            viewportHeight: 500,
            flows: false,
            enabled: true
        )
        #expect(rail1 != nil)

        let rail2 = model.rail(
            sections: sectionsV2,
            sectionsRevision: 2,
            columns: 3,
            rowHeight: 130,
            headerHeight: 28,
            viewportHeight: 500,
            flows: false,
            enabled: true
        )
        #expect(rail2 != nil)
        #expect((rail2?.height ?? 0) > (rail1?.height ?? 0))

        let de1 = PhoneDateScrollerMetrics.monthTitle(for: "2026-08-01", locale: Locale(identifier: "de_DE"))
        let de2 = PhoneDateScrollerMetrics.monthTitle(for: "2026-08-15", locale: Locale(identifier: "de_DE"))
        let en1 = PhoneDateScrollerMetrics.monthTitle(for: "2026-08-01", locale: Locale(identifier: "en_US"))
        #expect(de1 == de2)
        #expect(!de1.isEmpty && !en1.isEmpty)
    }

    @Test("ZoomSources Anker-Registrierung schützt vor veraltetem Unregister")
    @MainActor
    func zoomSourcesAnchorRegistration() {
        let sources = PhoneViewerZoomSources()
        let oldView = UIView(frame: CGRect(x: 10, y: 10, width: 100, height: 100))
        let newView = UIView(frame: CGRect(x: 20, y: 20, width: 100, height: 100))

        sources.registerAnchor(oldView, for: "a1")
        sources.registerAnchor(newView, for: "a1")
        // Altes Abmelden darf neuen Anker nicht entfernen
        sources.unregisterAnchor(oldView, for: "a1")
        sources.register(assetId: "a1", frame: CGRect(x: 5, y: 5, width: 50, height: 50))
        #expect(sources.frame(for: "a1") == CGRect(x: 5, y: 5, width: 50, height: 50))
    }
}
