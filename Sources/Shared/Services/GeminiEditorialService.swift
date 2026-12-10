import Foundation

// MARK: - EditorialTitleSuggestions

/// Kuratierte Titel-, Orts- und Ausgaben-Vorschläge aus dem Gemini Editorial Curator.
public struct EditorialTitleSuggestions: Codable, Equatable, Sendable {
    public let editorialTitel: String
    public let ortsZeile: String
    public let ausgabenHeader: String
    public let empfohleneSignatureID: String?

    public init(
        editorialTitel: String,
        ortsZeile: String,
        ausgabenHeader: String,
        empfohleneSignatureID: String?
    ) {
        self.editorialTitel = editorialTitel
        self.ortsZeile = ortsZeile
        self.ausgabenHeader = ausgabenHeader
        self.empfohleneSignatureID = empfohleneSignatureID
    }

    public static let leer = EditorialTitleSuggestions(
        editorialTitel: "",
        ortsZeile: "",
        ausgabenHeader: "",
        empfohleneSignatureID: nil
    )

    public var isEmpty: Bool {
        editorialTitel.isEmpty && ortsZeile.isEmpty && ausgabenHeader.isEmpty && empfohleneSignatureID == nil
    }
}

// MARK: - GeminiEditorialService

/// Schlägt auf Wunsch knappe Editorial-Titel im Magnum-/Monocle-Stil und eine passende
/// Share-Signature über ``GeminiClient`` vor. Prompt, Schema und Auswertung sind pur und
/// ohne Netz testbar (analog ``GeminiLookService``).
public enum GeminiEditorialService {

    public static var defaultModel: String { GeminiClient.defaultModel }

    // MARK: - Prompt

    public static func buildPrompt(
        city: String? = nil,
        country: String? = nil,
        solarPhase: SolarLightPhase? = nil,
        lookName: String? = nil,
        signatures: [ShareSignaturePreset] = ShareSignatureCatalog.alle
    ) -> String {
        var contextLines: [String] = []
        if let city, !city.isEmpty {
            if let country, !country.isEmpty {
                contextLines.append("- Location: \(city), \(country)")
            } else {
                contextLines.append("- Location: \(city)")
            }
        } else if let country, !country.isEmpty {
            contextLines.append("- Location: \(country)")
        }
        if let solarPhase {
            contextLines.append("- Light phase: \(solarPhase.rawValue)")
        }
        if let lookName, !lookName.isEmpty {
            contextLines.append("- Active film look: \(lookName)")
        }

        let contextBlock = contextLines.isEmpty
            ? "No extra EXIF location or look metadata provided."
            : contextLines.joined(separator: "\n")

        let sigList = signatures.map { sig in
            "- \(sig.id) (\"\(sig.name)\"): \(sig.subtitle)"
        }.joined(separator: "\n")

        return """
        You are an editorial art director (Monocle, Aperture, Magnum Photos) writing understated \
        print & monograph captions for a photographer.

        Context:
        \(contextBlock)

        Instructions:
        1. "editorialTitel": A concise, evocative German title (2 to 6 words) grounded in what \
        is actually visible in the photograph — restrained, documentary/poetic, NO cliché \
        adjectives like "atemberaubend", "magisch", "wunderschön" or "episch", NO camera filenames.
        2. "ortsZeile": A clean documentary location/atmosphere line in German uppercase or \
        editorial style (e.g. "ALTONA, HAMBURG · SPÄTES LICHT", max 6 words).
        3. "ausgabenHeader": A subtle magazine/plate header (e.g. "ISSUE NO. 14 · NORD", max 5 words).
        4. "empfohleneSignatureID": Pick the single best matching signature id from the list below \
        for this photo's light and mood, using the exact id.

        Available signatures:
        \(sigList)

        Return JSON only with the fields "editorialTitel", "ortsZeile", "ausgabenHeader", and \
        "empfohleneSignatureID".
        """
    }

    // MARK: - Schema

    public static func responseSchema(validSignatureIDs: [String]) -> [String: Any] {
        var sigProperty: [String: Any] = ["type": "STRING"]
        if !validSignatureIDs.isEmpty {
            sigProperty["enum"] = validSignatureIDs
        }

        return [
            "type": "OBJECT",
            "properties": [
                "editorialTitel": ["type": "STRING"],
                "ortsZeile": ["type": "STRING"],
                "ausgabenHeader": ["type": "STRING"],
                "empfohleneSignatureID": sigProperty,
            ],
            "required": ["editorialTitel", "ortsZeile", "ausgabenHeader", "empfohleneSignatureID"],
            "propertyOrdering": ["editorialTitel", "ortsZeile", "ausgabenHeader", "empfohleneSignatureID"],
        ]
    }

    // MARK: - Auswertung (pur)

    private struct RohAntwort: Decodable {
        let editorialTitel: String?
        let ortsZeile: String?
        let ausgabenHeader: String?
        let empfohleneSignatureID: String?
    }

    /// Tolerante Auswertung: ungültige oder unbekannte Signature-IDs werden auf `nil` gesetzt,
    /// defektes JSON liefert ``EditorialTitleSuggestions/leer`` ohne Throw.
    public static func parse(json: Data, validSignatureIDs: Set<String>) -> EditorialTitleSuggestions {
        let roh: RohAntwort
        if let decoded = try? JSONDecoder().decode(RohAntwort.self, from: json) {
            roh = decoded
        } else if let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] {
            roh = RohAntwort(
                editorialTitel: obj["editorialTitel"] as? String,
                ortsZeile: obj["ortsZeile"] as? String,
                ausgabenHeader: obj["ausgabenHeader"] as? String,
                empfohleneSignatureID: obj["empfohleneSignatureID"] as? String
            )
        } else {
            return .leer
        }

        let titel = (roh.editorialTitel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ort = (roh.ortsZeile ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let header = (roh.ausgabenHeader ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let rawSig = (roh.empfohleneSignatureID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let validSig = (!rawSig.isEmpty && validSignatureIDs.contains(rawSig)) ? rawSig : nil

        return EditorialTitleSuggestions(
            editorialTitel: titel,
            ortsZeile: ort,
            ausgabenHeader: header,
            empfohleneSignatureID: validSig
        )
    }

    // MARK: - Anfrage

    public static func requestSuggestions(
        imageJPEG: Data,
        city: String? = nil,
        country: String? = nil,
        solarPhase: SolarLightPhase? = nil,
        lookName: String? = nil,
        signatures: [ShareSignaturePreset] = ShareSignatureCatalog.alle,
        model: String? = nil,
        apiKey: String
    ) async throws -> EditorialTitleSuggestions {
        let validIDs = signatures.map(\.id)
        let jsonData = try await GeminiClient.generateJSON(
            prompt: buildPrompt(
                city: city,
                country: country,
                solarPhase: solarPhase,
                lookName: lookName,
                signatures: signatures
            ),
            imageJPEG: imageJPEG,
            responseSchema: responseSchema(validSignatureIDs: validIDs),
            model: model ?? GeminiClient.defaultModel,
            apiKey: apiKey,
            logLabel: "EditorialCurator"
        )

        let result = parse(json: jsonData, validSignatureIDs: Set(validIDs))
        if result.isEmpty {
            let text = String(data: jsonData, encoding: .utf8) ?? ""
            AppLogger.ui.warning("EditorialCurator: unbrauchbare Antwort: \(String(text.prefix(500)))")
            throw GeminiError.emptyResponse
        }
        return result
    }
}
