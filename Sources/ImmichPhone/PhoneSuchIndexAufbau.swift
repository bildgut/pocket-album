import Foundation

/// Baut den lokalen Suchindex (Vollaufbau oder inkrementelles `updatedAt`-Delta)
/// über paginierte `POST /api/search/metadata`-Anfragen.
enum PhoneSuchIndexAufbau {
    struct Fortschritt: Sendable, Equatable {
        let geladen: Int
        let gesamt: Int?
        let istDelta: Bool
    }

    private static let seitenGroesse = 1000
    /// Kleiner Überlapp beim Delta, um leichte Uhrzeitabweichungen zwischen Gerät und
    /// Server abzufangen. Doppelte IDs werden beim Zusammenführen überschrieben.
    private static let deltaUeberlapp: TimeInterval = 60

    static func aufbauen(
        apiClient: ImmichAPIClient,
        vorher: PhoneSuchIndex?,
        geteilteAlben: [String] = PhoneGeteilteAlben.aktuell,
        jetzt: Date = Date(),
        fortschritt: (@Sendable (Fortschritt) -> Void)? = nil
    ) async throws -> PhoneSuchIndex {
        if let vorher, vorher.kannDelta(jetzt: jetzt, geteilteAlben: geteilteAlben) {
            return try await deltaAufbauen(
                apiClient: apiClient,
                vorher: vorher,
                jetzt: jetzt,
                fortschritt: fortschritt
            )
        }
        return try await vollAufbauen(
            apiClient: apiClient,
            geteilteAlben: geteilteAlben,
            jetzt: jetzt,
            fortschritt: fortschritt
        )
    }

    private static func vollAufbauen(
        apiClient: ImmichAPIClient,
        geteilteAlben: [String],
        jetzt: Date,
        fortschritt: (@Sendable (Fortschritt) -> Void)?
    ) async throws -> PhoneSuchIndex {
        let filter = SearchFilter.visibleLibrary(type: nil).mitGeteiltenAlben(geteilteAlben)
        let gesamt = try? await apiClient.searchStatistics(filter: filter)
        fortschritt?(Fortschritt(geladen: 0, gesamt: gesamt, istDelta: false))

        let assets = try await ladeAlleSeiten(
            filter: filter,
            apiClient: apiClient,
            gesamt: gesamt,
            istDelta: false,
            fortschritt: fortschritt
        )
        return PhoneSuchIndex.bauen(
            aus: assets,
            basis: apiClient.baseURL.absoluteString,
            geteilteAlben: geteilteAlben,
            aufgebautAm: jetzt,
            letzterDeltaStand: jetzt
        )
    }

    private static func deltaAufbauen(
        apiClient: ImmichAPIClient,
        vorher: PhoneSuchIndex,
        jetzt: Date,
        fortschritt: (@Sendable (Fortschritt) -> Void)?
    ) async throws -> PhoneSuchIndex {
        let referenz = vorher.letzterDeltaStand ?? vorher.aufgebautAm
        let seit = referenz.addingTimeInterval(-deltaUeberlapp)

        var filter = SearchFilter()
        filter.updatedAt = .onOrAfter(seit)
        fortschritt?(Fortschritt(geladen: 0, gesamt: nil, istDelta: true))

        let geaendert = try await ladeAlleSeiten(
            filter: filter,
            apiClient: apiClient,
            gesamt: nil,
            istDelta: true,
            fortschritt: fortschritt
        )

        var aktualisierte: [Asset] = []
        var entfernteIds = Set<String>()
        aktualisierte.reserveCapacity(geaendert.count)

        for asset in geaendert {
            let verstecktOderArchiv = asset.isTrashed
                || asset.isArchived
                || asset.visibility == .archive
                || asset.visibility == .hidden
                || asset.visibility == .locked
            if verstecktOderArchiv {
                entfernteIds.insert(asset.id)
            } else {
                aktualisierte.append(asset)
            }
        }

        return vorher.zusammengefuehrt(
            aktualisierte: aktualisierte,
            entfernteIds: entfernteIds,
            aufgebautAm: jetzt,
            letzterDeltaStand: jetzt
        )
    }

    private static func ladeAlleSeiten(
        filter: SearchFilter,
        apiClient: ImmichAPIClient,
        gesamt: Int?,
        istDelta: Bool,
        fortschritt: (@Sendable (Fortschritt) -> Void)?
    ) async throws -> [Asset] {
        var assets: [Asset] = []
        var cursor: String?
        var seenCursors = Set<String>()

        repeat {
            try Task.checkCancellation()
            let page = try await apiClient.searchAssets(query: AssetSearchQuery(
                filter: filter,
                cursor: cursor,
                size: seitenGroesse,
                withExif: true,
                withPeople: true
            ))
            let items = page.items ?? []
            assets.append(contentsOf: items)
            fortschritt?(Fortschritt(geladen: assets.count, gesamt: gesamt, istDelta: istDelta))

            cursor = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if items.isEmpty { cursor = nil }
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw APIError.operationFailed("Die Suche lieferte denselben Cursor zweimal.")
            }
        } while cursor != nil

        return assets
    }
}
