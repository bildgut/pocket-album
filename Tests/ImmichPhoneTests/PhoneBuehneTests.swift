import AVFoundation
import Testing
import UIKit
@testable import ImmichPhone

@Suite("PhoneBuehne")
@MainActor
struct PhoneBuehneTests {

    private func makeImage(color: UIColor = .systemPink) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    @Test("Referenzzählung für Szenen behält Zustand bis zur letzten Trennung")
    func refCountedSceneTransitions() {
        let buehne = PhoneBuehne()
        let bild = makeImage()
        let spieler = AVPlayer()

        #expect(!buehne.angeschlossen)
        #expect(buehne.szenen == 0)

        buehne.szeneKam()
        buehne.zeige(bild)
        buehne.zeige(spieler: spieler)
        #expect(buehne.angeschlossen)
        #expect(buehne.szenen == 1)

        // Zweite Szene verbindet sich vor Trennung der ersten
        buehne.szeneKam()
        #expect(buehne.szenen == 2)

        buehne.szeneGing()
        #expect(buehne.angeschlossen)
        #expect(buehne.szenen == 1)
        #expect(buehne.bild != nil)
        #expect(buehne.spieler === spieler)

        // Erst beim Wegfall der letzten Szene werden Bild und Spieler freigegeben
        buehne.szeneGing()
        #expect(!buehne.angeschlossen)
        #expect(buehne.szenen == 0)
        #expect(buehne.bild == nil)
        #expect(buehne.spieler == nil)
    }

    @Test("szeneGing unterschreitet niemals Null")
    func underflowGuard() {
        let buehne = PhoneBuehne()
        buehne.szeneGing()
        buehne.szeneGing()
        #expect(buehne.szenen == 0)
        #expect(!buehne.angeschlossen)
    }

    @Test("nimmSpielerZurueck prüft Identität gegen aktiven Player")
    func playerIdentityGuard() {
        let buehne = PhoneBuehne()
        let alterSpieler = AVPlayer()
        let neuerSpieler = AVPlayer()

        buehne.szeneKam()
        buehne.zeige(spieler: neuerSpieler)

        // Ein verspätetes Aufräumen des alten Players darf den neuen nicht entfernen
        buehne.nimmSpielerZurueck(alterSpieler)
        #expect(buehne.spieler === neuerSpieler)

        buehne.nimmSpielerZurueck(neuerSpieler)
        #expect(buehne.spieler == nil)
    }

    @Test("raeumen entfernt nur das Bild und lässt einen laufenden Spieler unangetastet")
    func raeumenKeepsPlayer() {
        let buehne = PhoneBuehne()
        let bild = makeImage()
        let spieler = AVPlayer()

        buehne.szeneKam()
        buehne.zeige(bild)
        buehne.zeige(spieler: spieler)

        buehne.raeumen()
        #expect(buehne.bild == nil)
        #expect(buehne.spieler === spieler)
    }
}
