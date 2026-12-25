import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneImportFortschritt")
@MainActor
struct PhoneImportFortschrittTests {

    private func summary(hochgeladen: Int = 2, duplikate: Int = 1, fehlgeschlagen: Int = 0) -> PhoneImportZusammenfassung {
        PhoneImportZusammenfassung(
            hochgeladen: hochgeladen,
            duplikate: duplikate,
            insAlbumHinzugefuegt: 0,
            fehlgeschlagen: fehlgeschlagen,
            abgebrochen: false,
            fehlerMeldungen: []
        )
    }

    @Test("fortschritt schützt vor Division durch Null und klemmt auf 1.0")
    func progressBounds() {
        let state = PhoneImportFortschritt()
        #expect(state.fortschritt == 0)

        state.starte(gesamt: 0, task: Task {})
        #expect(state.fortschritt == 0)
        #expect(state.gesamt == 0)

        state.starte(gesamt: -5, task: Task {})
        #expect(state.gesamt == 0)
        #expect(state.fortschritt == 0)

        state.starte(gesamt: 4, task: Task {})
        state.aktualisiere(erledigt: 2, hochgeladen: 2, duplikate: 0, fehlgeschlagen: 0, aktuellerName: "IMG_1.JPG")
        #expect(state.fortschritt == 0.5)

        state.aktualisiere(erledigt: 10, hochgeladen: 4, duplikate: 0, fehlgeschlagen: 0, aktuellerName: nil)
        #expect(state.fortschritt == 1.0)
    }

    @Test("statusText deckt alle Zustandszweige korrekt ab")
    func statusTextBranches() {
        let state = PhoneImportFortschritt()
        state.starte(gesamt: 0, task: Task {})
        let preparing = state.statusText
        #expect(!preparing.isEmpty)

        state.starte(gesamt: 3, task: Task {})
        state.aktualisiere(erledigt: 1, hochgeladen: 1, duplikate: 0, fehlgeschlagen: 0, aktuellerName: "Foto.HEIC")
        let withName = state.statusText
        #expect(withName.contains("2"))
        #expect(withName.contains("3"))
        #expect(withName.contains("Foto.HEIC"))

        state.aktualisiere(erledigt: 9, hochgeladen: 3, duplikate: 0, fehlgeschlagen: 0, aktuellerName: nil)
        let cappedWithoutName = state.statusText
        #expect(cappedWithoutName.contains("3"))
        #expect(!cappedWithoutName.contains("10"))

        state.abbrechen()
        let cancelling = state.statusText
        #expect(cancelling != cappedWithoutName)
    }

    @Test("starte bricht einen vorigen Lauf ab und setzt alle Zähler sowie die Zusammenfassung zurück")
    func starteCancelsPreviousAndResets() async {
        let state = PhoneImportFortschritt()
        state.beende(zusammenfassung: summary())
        #expect(state.letzteZusammenfassung != nil)

        let ersterTask = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(60))
        }
        state.starte(gesamt: 5, task: ersterTask)
        state.aktualisiere(erledigt: 3, hochgeladen: 2, duplikate: 1, fehlgeschlagen: 0, aktuellerName: "a.jpg")
        #expect(state.letzteZusammenfassung == nil)
        #expect(state.istAktiv)

        let zweiterTask = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(60))
        }
        defer { zweiterTask.cancel() }
        state.starte(gesamt: 2, task: zweiterTask)

        #expect(ersterTask.isCancelled)
        #expect(!zweiterTask.isCancelled)
        #expect(state.gesamt == 2)
        #expect(state.erledigt == 0)
        #expect(state.hochgeladen == 0)
        #expect(state.duplikate == 0)
        #expect(state.fehlgeschlagen == 0)
        #expect(state.aktuellerName == nil)
        #expect(!state.brichtAb)
    }

    @Test("abbrechen ist idempotent und im Leerlauf ein No-Op")
    func abbrechenIdempotency() {
        let state = PhoneImportFortschritt()
        state.abbrechen()
        #expect(!state.brichtAb)
        #expect(!state.istAktiv)

        let task = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(60))
        }
        state.starte(gesamt: 1, task: task)
        state.abbrechen()
        #expect(state.brichtAb)
        #expect(task.isCancelled)

        state.abbrechen()
        #expect(state.brichtAb)

        let endSummary = summary(hochgeladen: 1, duplikate: 0)
        state.beende(zusammenfassung: endSummary)
        #expect(!state.istAktiv)
        #expect(!state.brichtAb)
        #expect(state.letzteZusammenfassung == endSummary)

        state.verwerfeZusammenfassung()
        #expect(state.letzteZusammenfassung == nil)
    }
}
