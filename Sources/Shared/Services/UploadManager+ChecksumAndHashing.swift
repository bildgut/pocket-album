import Foundation
import CryptoKit

extension UploadManager {
    // MARK: - Checksum Validation Helpers

    /// Returns true for ~10 % of non-duplicate uploads (deterministic via arc4random).
    func shouldValidateChecksum() -> Bool {
        Double(arc4random()) / Double(UInt32.max) < checksumSampleRate
    }

    /// Fetch the server-side checksum (base64) via GET /api/assets/:id.
    func fetchServerChecksum(assetId: String) async throws -> String? {
        let asset = try await apiClient.getAssetDetail(id: assetId)
        return asset.checksum
    }

    /// Convert a base64-encoded SHA-1 (Immich API format) to lowercase hex.
    func base64ToHex(_ base64: String) -> String {
        ChecksumHex.fromBase64(base64) ?? ""
    }

    // MARK: - Hashing Helper

    /// SHA-1 über den gesamten Dateiinhalt, gepuffert statt am Stück im Speicher.
    ///
    /// `static` und nicht mehr `private`, damit der Aufruf in einen
    /// `Task.detached` wandern kann, ohne `self` einzufangen — und damit die
    /// Pufferschleife testbar wird. **Nie direkt aus `@MainActor`-Kontext
    /// aufrufen:** Die Funktion ist synchron und liest die ganze Datei; auf dem
    /// Hauptthread friert dabei die Oberfläche ein.
    nonisolated static func computeSHA1(url: URL) -> String? {
        guard let inputStream = InputStream(url: url) else { return nil }
        inputStream.open()
        defer { inputStream.close() }

        // `InputStream(url:)` prüft nicht, ob die Datei existiert, und `open()`
        // meldet den Fehlschlag ausschließlich über den Status. Ohne diese Prüfung
        // lief die Schleife null Mal durch und die Funktion lieferte den SHA-1 der
        // *leeren* Datei — einen gültig aussehenden, falschen Wert. Der `guard let
        // hash`-Wächter im Upload greift dann nicht, und der Vorab-Abgleich fragt
        // den Server nach dem Leer-Hash: Existiert dort irgendein 0-Byte-Asset,
        // gilt der Upload als dessen Dublette und ein fremdes Asset landet im Album.
        guard inputStream.streamStatus != .error, inputStream.streamError == nil else {
            return nil
        }

        var hasher = Insecure.SHA1()
        let bufferSize = 256 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        while inputStream.hasBytesAvailable {
            let readBytes = inputStream.read(&buffer, maxLength: bufferSize)
            // −1 heißt Lesefehler, 0 heißt Dateiende. Beides gemeinsam abzubrechen
            // gab den Hash des bis dahin Gelesenen als den der ganzen Datei aus —
            // bei einem Fehler mitten in einer großen Datei also den Hash eines
            // Bruchstücks.
            if readBytes < 0 { return nil }
            if readBytes == 0 { break }
            hasher.update(data: buffer[0..<readBytes])
        }

        let hash = hasher.finalize()
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }
}
