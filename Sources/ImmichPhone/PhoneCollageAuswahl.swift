import Foundation
import Observation

/// Zustand der Mehrfachauswahl für eine Bento-Collage in Pocket Album (iOS).
///
/// Verwaltet eine geordnete Auswahl von bis zu ``BentoCollageLimits/maxPhotos`` (9)
/// Foto-IDs, damit die Reihenfolge der Kacheln beim Antippen erhalten bleibt.
@Observable
@MainActor
final class PhoneCollageAuswahl {
    var istAktiv = false
    private(set) var gewaehlteIds: [String] = []

    var anzahl: Int { gewaehlteIds.count }
    var istBereitFuerCollage: Bool { gewaehlteIds.count >= BentoCollageLimits.minPhotos }

    func nummer(fuer assetId: String) -> Int? {
        gewaehlteIds.firstIndex(of: assetId).map { $0 + 1 }
    }

    func toggle(eintrag: PhoneAlbumGridEintrag) {
        guard !eintrag.isVideo else { return }
        if let idx = gewaehlteIds.firstIndex(of: eintrag.id) {
            gewaehlteIds.remove(at: idx)
            if gewaehlteIds.isEmpty {
                istAktiv = false
            }
        } else if gewaehlteIds.count < BentoCollageLimits.maxPhotos {
            gewaehlteIds.append(eintrag.id)
        }
    }

    @discardableResult
    func starteMit(eintrag: PhoneAlbumGridEintrag) -> Bool {
        guard !eintrag.isVideo else { return false }
        istAktiv = true
        gewaehlteIds = [eintrag.id]
        return true
    }

    @discardableResult
    func waehleFallsNoetig(eintrag: PhoneAlbumGridEintrag) -> Bool {
        guard !eintrag.isVideo,
              !gewaehlteIds.contains(eintrag.id),
              gewaehlteIds.count < BentoCollageLimits.maxPhotos else { return false }
        istAktiv = true
        gewaehlteIds.append(eintrag.id)
        return true
    }

    func starte() {
        istAktiv = true
        gewaehlteIds = []
    }

    func beende() {
        istAktiv = false
        gewaehlteIds = []
    }

    /// Synchronisiert Änderungen aus dem Editor-Sheet (Entfernen, Neuordnen, Undo)
    /// zurück in die Grid-Auswahl.
    func sync(ids: [String]) {
        gewaehlteIds = Array(ids.prefix(BentoCollageLimits.maxPhotos))
        if gewaehlteIds.isEmpty {
            istAktiv = false
        }
    }

    func inputs(aus feed: PhonePhotoFeed) -> [BentoPhotoInput] {
        gewaehlteIds.map { id in
            if let asset = feed.asset(fuer: id) {
                return BentoPhotoInput(asset: asset)
            }
            return BentoPhotoInput(id: id)
        }
    }
}
