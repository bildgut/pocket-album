import Foundation

/// Zentrales Berechtigungs-Gate für schreibende und destruktive UI-Aktionen
/// auf Basis von ``KeyRechte``.
///
/// Einheitliche Quelle für AppKit-Kontextmenüs, SwiftUI-Auswahlleisten,
/// Detail-Toolbar und Pocket-Album-Ansichten.
struct ScopeActionGate: Equatable, Sendable {
    let rechte: KeyRechte

    init(rechte: KeyRechte = KeyRechte()) {
        self.rechte = rechte
    }

    /// Favorit setzen, Archivieren, Ort zuweisen, Drehen, Bewerten.
    var canFavoriteOrArchive: Bool { rechte.canUpdateAssets }
    var canAssignLocation: Bool { rechte.canUpdateAssets }
    var canRotateAsset: Bool { rechte.canUpdateAssets }

    /// Nicht-destruktiver Bearbeiten-Modus lädt eine neue Fassung hoch und
    /// aktualisiert Metadaten/Stapel.
    var canEditAsset: Bool { rechte.canUpdateAssets && rechte.canUploadAssets }

    /// In den Papierkorb verschieben, wiederherstellen oder endgültig löschen.
    var canDeleteAssets: Bool { rechte.canDeleteAssets }

    /// Bestehendes Asset durch eine lokale Datei ersetzen (Upload + Löschen).
    var canReplaceAsset: Bool { rechte.canUploadAssets && rechte.canDeleteAssets }

    /// Medien hochladen (Drag & Drop, Apple Fotos Sync, Files Upload-Ordner).
    var canUploadAssets: Bool { rechte.canUploadAssets }

    /// Album-Zugehörigkeit und Album-Verwaltung.
    var canAddToAlbum: Bool { rechte.darf(KeyRechte.albumAssetCreate) || rechte.canCreateAlbums }
    var canRemoveFromAlbum: Bool { rechte.darf(KeyRechte.albumAssetDelete) }
    var canSetAlbumCover: Bool { rechte.darf(KeyRechte.albumUpdate) }
    var canCreateAlbums: Bool { rechte.canCreateAlbums }
    var canRenameAlbums: Bool { rechte.darf(KeyRechte.albumUpdate) }
    var canDeleteAlbums: Bool { rechte.canDeleteAlbums }

    /// Tags zuweisen / neu anlegen.
    var canAssignTags: Bool { rechte.darf("tag.asset") }
    var canCreateTags: Bool { rechte.darf("tag.create") }

    /// Stapel anlegen / auflösen.
    var canCreateStacks: Bool { rechte.canCreateStacks }
    var canDeleteStacks: Bool { rechte.darf("stack.delete") }

    /// Öffentliche Shared Links erstellen oder erweitern.
    var canCreateSharedLinks: Bool { rechte.canCreateSharedLinks }

    /// Hochgeladene Dateien in der Dateien-App automatisch in Alben legen.
    var canCreateUploadAlbum: Bool { rechte.canUploadAssets && rechte.canCreateAlbums }

    static func disabledHint(for action: String) -> String {
        "\(action) ist mit den aktuellen API-Key-Rechten nicht erlaubt."
    }
}
