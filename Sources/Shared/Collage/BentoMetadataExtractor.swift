import Foundation

/// Leitet Ort (Geolocation/EXIF), Datumsangabe und Titel-Vorschlag aus den
/// ausgewählten Fotos einer Bento-Collage ab.
enum BentoMetadataExtractor {

    private struct DayKey: Comparable, Hashable {
        let year: Int
        let month: Int
        let day: Int

        static func < (lhs: DayKey, rhs: DayKey) -> Bool {
            if lhs.year != rhs.year { return lhs.year < rhs.year }
            if lhs.month != rhs.month { return lhs.month < rhs.month }
            return lhs.day < rhs.day
        }
    }

    static func extract(
        from inputs: [BentoPhotoInput],
        albumTitle: String? = nil,
        locale: Locale = Locale(identifier: "de_DE")
    ) -> BentoCollageMetadata {
        let title = cleanAlbumTitle(albumTitle)
        let location = dominantLocation(from: inputs, locale: locale)
        let dateText = formattedDateRange(from: inputs, locale: locale)
        return BentoCollageMetadata(
            title: title,
            location: location,
            dateText: dateText,
            showTitle: true,
            showLocation: !location.isEmpty,
            showDate: !dateText.isEmpty
        )
    }

    /// Entfernt ein etwaiges Smart-Album-Spiegelpräfix (`✦ `) und überflüssigen Leerraum.
    static func cleanAlbumTitle(_ rawTitle: String?) -> String {
        guard var title = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return ""
        }
        if title.hasPrefix("✦ ") {
            title = String(title.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return title
    }

    /// Ermittelt den dominierenden Ort: erst Stadt, dann Region/Bundesland, sonst Land (übersetzt).
    static func dominantLocation(
        from inputs: [BentoPhotoInput],
        locale: Locale = Locale(identifier: "de_DE")
    ) -> String {
        let cities = inputs.compactMap { normalizedNonEmpty($0.city) }
        if !cities.isEmpty {
            let ranked = rankedFrequencies(cities)
            if ranked.count >= 2 {
                let total = cities.count
                let firstShare = Double(ranked[0].count) / Double(total)
                let secondShare = Double(ranked[1].count) / Double(total)
                if firstShare >= 0.30 && secondShare >= 0.30 && ranked[0].key != ranked[1].key {
                    return "\(ranked[0].display) & \(ranked[1].display)"
                }
            }
            if let top = ranked.first {
                return top.display
            }
        }

        let states = inputs.compactMap { normalizedNonEmpty($0.state) }
        if let topState = rankedFrequencies(states).first {
            return topState.display
        }

        let countries = inputs.compactMap { normalizedNonEmpty($0.country) }
            .map { Laendernamen.anzeigename(fuer: $0, sprache: locale) }
        if let topCountry = rankedFrequencies(countries).first {
            return topCountry.display
        }

        return ""
    }

    /// Formatiert den Datumsbereich der Fotos ohne Zeitzonen-Verschiebung direkt aus `localDateTime` / `fileCreatedAt`.
    static func formattedDateRange(
        from inputs: [BentoPhotoInput],
        locale: Locale = Locale(identifier: "de_DE")
    ) -> String {
        let days = inputs.compactMap { parseDayKey(from: $0) }
        guard let minDay = days.min(), let maxDay = days.max() else {
            return ""
        }

        let monthNames = fullMonthNames(locale: locale)
        let shortMonthNames = shortMonthNames(locale: locale)

        if minDay == maxDay {
            return "\(minDay.day). \(monthNames[minDay.month - 1]) \(minDay.year)"
        }
        if minDay.year == maxDay.year && minDay.month == maxDay.month {
            return "\(minDay.day).–\(maxDay.day). \(monthNames[minDay.month - 1]) \(minDay.year)"
        }
        if minDay.year == maxDay.year {
            return "\(minDay.day). \(shortMonthNames[minDay.month - 1]) – \(maxDay.day). \(shortMonthNames[maxDay.month - 1]) \(minDay.year)"
        }
        return "\(minDay.day). \(shortMonthNames[minDay.month - 1]) \(minDay.year) – \(maxDay.day). \(shortMonthNames[maxDay.month - 1]) \(maxDay.year)"
    }

    // MARK: - Private Helpers

    private static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private struct RankedValue {
        let key: String
        let display: String
        let count: Int
        let firstIndex: Int
    }

    private static func rankedFrequencies(_ values: [String]) -> [RankedValue] {
        var counts: [String: (display: String, count: Int, firstIndex: Int)] = [:]
        for (idx, value) in values.enumerated() {
            let key = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if var existing = counts[key] {
                existing.count += 1
                counts[key] = existing
            } else {
                counts[key] = (display: value, count: 1, firstIndex: idx)
            }
        }
        return counts.map { RankedValue(key: $0.key, display: $0.value.display, count: $0.value.count, firstIndex: $0.value.firstIndex) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.firstIndex < rhs.firstIndex
            }
    }

    private static func parseDayKey(from input: BentoPhotoInput) -> DayKey? {
        if let local = input.localDateTime, let key = parseISODayPrefix(local) {
            return key
        }
        return parseISODayPrefix(input.fileCreatedAt)
    }

    private static func parseISODayPrefix(_ raw: String) -> DayKey? {
        guard raw.count >= 10 else { return nil }
        let prefix = String(raw.prefix(10))
        let parts = prefix.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1900...2200).contains(year),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }
        return DayKey(year: year, month: month, day: day)
    }

    private static func fullMonthNames(locale: Locale) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = locale
        if let symbols = formatter.monthSymbols, symbols.count == 12 {
            return symbols
        }
        return [
            "Januar", "Februar", "März", "April", "Mai", "Juni",
            "Juli", "August", "September", "Oktober", "November", "Dezember",
        ]
    }

    private static func shortMonthNames(locale: Locale) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = locale
        if let symbols = formatter.shortMonthSymbols, symbols.count == 12 {
            return symbols
        }
        return [
            "Jan.", "Feb.", "März", "Apr.", "Mai", "Juni",
            "Juli", "Aug.", "Sep.", "Okt.", "Nov.", "Dez.",
        ]
    }
}
