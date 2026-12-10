import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneCollageAuswahl")
struct PhoneCollageAuswahlTests {

    @Test("Begrenzt auf 9 Fotos, erhält Reihenfolge und ignoriert Videos")
    @MainActor
    func selectionRules() {
        let auswahl = PhoneCollageAuswahl()
        auswahl.starte()
        #expect(auswahl.istAktiv)
        #expect(!auswahl.istBereitFuerCollage)

        let video = PhoneAlbumGridEintrag(id: "vid", isVideo: true, duration: "00:00:10.000", isFavorite: false)
        auswahl.toggle(eintrag: video)
        #expect(auswahl.anzahl == 0)

        for i in 1...10 {
            auswahl.toggle(eintrag: PhoneAlbumGridEintrag(id: "img-\(i)"))
        }
        #expect(auswahl.anzahl == 9)
        #expect(auswahl.nummer(fuer: "img-1") == 1)
        #expect(auswahl.nummer(fuer: "img-9") == 9)
        #expect(auswahl.nummer(fuer: "img-10") == nil)
        #expect(auswahl.istBereitFuerCollage)

        auswahl.toggle(eintrag: PhoneAlbumGridEintrag(id: "img-2"))
        #expect(auswahl.anzahl == 8)
        #expect(auswahl.nummer(fuer: "img-3") == 2)

        auswahl.beende()
        #expect(!auswahl.istAktiv)
        #expect(auswahl.anzahl == 0)
    }

    @Test("Long-Press startet mit gewähltem Foto, ignoriert Videos und beendet automatisch bei 0 Fotos")
    @MainActor
    func longPressStartAndAutoExit() {
        let auswahl = PhoneCollageAuswahl()
        let video = PhoneAlbumGridEintrag(id: "vid", isVideo: true, duration: "00:00:05.000", isFavorite: false)
        let foto1 = PhoneAlbumGridEintrag(id: "foto-1")
        let foto2 = PhoneAlbumGridEintrag(id: "foto-2")

        #expect(!auswahl.starteMit(eintrag: video))
        #expect(!auswahl.istAktiv)

        #expect(auswahl.starteMit(eintrag: foto1))
        #expect(auswahl.istAktiv)
        #expect(auswahl.nummer(fuer: "foto-1") == 1)

        // Erneuter Long-Press auf bereits gewähltes Foto lässt Auswahl unberührt; auf neues Foto ergänzt
        #expect(!auswahl.waehleFallsNoetig(eintrag: foto1))
        #expect(auswahl.waehleFallsNoetig(eintrag: foto2))
        #expect(auswahl.anzahl == 2)
        #expect(auswahl.nummer(fuer: "foto-2") == 2)

        // Beide abwählen -> Auto-Exit bei 0 Fotos
        auswahl.toggle(eintrag: foto2)
        #expect(auswahl.istAktiv)
        #expect(auswahl.anzahl == 1)
        #expect(auswahl.istBereitFuerCollage)

        auswahl.toggle(eintrag: foto1)
        #expect(!auswahl.istAktiv)
        #expect(auswahl.anzahl == 0)
        #expect(!auswahl.istBereitFuerCollage)
    }

    @Test("sync(ids:) übernimmt Entfernungen aus dem Studio zurück und beendet bei 0 Fotos")
    @MainActor
    func syncFromEditor() {
        let auswahl = PhoneCollageAuswahl()
        auswahl.starte()
        for i in 1...4 {
            auswahl.toggle(eintrag: PhoneAlbumGridEintrag(id: "id-\(i)"))
        }
        #expect(auswahl.anzahl == 4)

        auswahl.sync(ids: ["id-3", "id-1"])
        #expect(auswahl.istAktiv)
        #expect(auswahl.gewaehlteIds == ["id-3", "id-1"])
        #expect(auswahl.nummer(fuer: "id-3") == 1)

        auswahl.sync(ids: [])
        #expect(!auswahl.istAktiv)
        #expect(auswahl.anzahl == 0)
    }
}
