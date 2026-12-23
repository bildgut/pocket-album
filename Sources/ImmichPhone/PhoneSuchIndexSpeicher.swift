import Foundation

/// Liest und schreibt den optionalen lokalen Suchindex LZFSE-komprimiert als
/// `entdecken_suchindex.lzfse` im `supportDirectory`.
struct PhoneSuchIndexSpeicher: Sendable {
    let datei: URL

    static var standard: PhoneSuchIndexSpeicher {
        PhoneSuchIndexSpeicher(datei: AppEnvironment.supportDirectory.appending(path: "entdecken_suchindex.lzfse"))
    }

    func laden(basis: URL) -> PhoneSuchIndex? {
        guard let komprimiert = try? Data(contentsOf: datei) else { return nil }
        let index: PhoneSuchIndex
        do {
            let roh = try (komprimiert as NSData).decompressed(using: .lzfse) as Data
            index = try JSONDecoder().decode(PhoneSuchIndex.self, from: roh)
        } catch {
            AppLogger.cache.error("Lokaler Suchindex nicht lesbar: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard index.version == PhoneSuchIndex.aktuelleVersion,
              index.basis == basis.absoluteString
        else { return nil }
        return index
    }

    func speichern(_ index: PhoneSuchIndex) throws {
        let roh = try JSONEncoder().encode(index)
        let komprimiert = try (roh as NSData).compressed(using: .lzfse) as Data
        try komprimiert.write(to: datei, options: .atomic)
    }

    func dateiGroesseBytes() -> Int64? {
        let werte = try? FileManager.default.attributesOfItem(atPath: datei.path)
        return (werte?[.size] as? NSNumber)?.int64Value
    }

    func loeschen() {
        try? FileManager.default.removeItem(at: datei)
    }
}
