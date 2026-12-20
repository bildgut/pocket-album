import Foundation

/// Dekodiert Immich-v4-Zod-Validierungsfehler sowie klassische NestJS-Fehlerantworten
/// in eine kompakte, lesbare Meldung für Logs und Fehlerspeicher.
enum ImmichValidationError {
    /// Parst HTTP-400-Antworten aus Immich v4 (`{ message?, issues?: [{ path?, message, code? }] }`)
    /// sowie NestJS-Standardantworten (`{ message: String | [String], error?: String }`).
    static func parse(from data: Data, maxLength: Int = 300) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        var parts: [String] = []

        if let issues = json["issues"] as? [[String: Any]] {
            for issue in issues {
                guard let message = (issue["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !message.isEmpty else { continue }
                let pathItems = (issue["path"] as? [Any] ?? []).compactMap { item -> String? in
                    if let s = item as? String { return s }
                    if let n = item as? NSNumber { return n.stringValue }
                    return nil
                }
                if pathItems.isEmpty {
                    parts.append(message)
                } else {
                    parts.append("\(pathItems.joined(separator: ".")): \(message)")
                }
            }
        }

        if parts.isEmpty {
            if let message = json["message"] as? String {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            } else if let messages = json["message"] as? [String] {
                parts.append(contentsOf: messages.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            } else if let error = json["error"] as? String {
                let trimmed = error.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { parts.append(trimmed) }
            }
        }

        guard !parts.isEmpty else { return nil }
        let joined = parts.joined(separator: ", ")
        if joined.count > maxLength {
            return String(joined.prefix(maxLength - 1)) + "…"
        }
        return joined
    }
}
