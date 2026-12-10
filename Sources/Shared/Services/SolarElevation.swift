import Foundation

// MARK: - SolarLightPhase

/// Fotografische Lichtphase abgeleitet aus dem lokalen Sonnenstand (NOAA-Algorithmus).
public enum SolarLightPhase: String, Codable, Hashable, Sendable {
    case goldenHour = "GOLDENE STUNDE"
    case blueHour = "BLAUE STUNDE"
    case daylight = "TAGESLICHT"
    case night = "NACHT"
}

// MARK: - SolarReading

/// Ergebnis einer lokalen Sonnenstandsberechnung für Zeit und GPS-Koordinate.
public struct SolarReading: Equatable, Hashable, Sendable {
    public let elevationDegrees: Double
    public let phase: SolarLightPhase

    public init(elevationDegrees: Double, phase: SolarLightPhase) {
        self.elevationDegrees = elevationDegrees
        self.phase = phase
    }

    /// Kompaktes Editorial-Abzeichen, z. B. `"BLAUE STUNDE · -3°"` oder `"GOLDENE STUNDE · +4°"`.
    public var formattedBadge: String {
        let rounded = Int(elevationDegrees.rounded())
        let degreeText: String
        if rounded > 0 {
            degreeText = "+\(rounded)°"
        } else {
            degreeText = "\(rounded)°"
        }
        return "\(phase.rawValue) · \(degreeText)"
    }
}

// MARK: - SolarElevation

/// Reine Offline-Berechnung des Sonnenstands nach den NOAA Solar Calculation Equations.
/// Benötigt keinerlei Netzwerkzugriff oder externe APIs.
public enum SolarElevation {

    /// Berechnet Sonnenhöhe (in Grad über dem Horizont) und fotografische Lichtphase.
    ///
    /// - Returns: `nil`, falls Koordinaten nicht endlich sind oder außerhalb `[-90, 90]` / `[-180, 180]` liegen.
    public static func reading(for date: Date, latitude: Double, longitude: Double) -> SolarReading? {
        guard latitude.isFinite,
              longitude.isFinite,
              latitude >= -90.0, latitude <= 90.0,
              longitude >= -180.0, longitude <= 180.0
        else {
            return nil
        }

        let elevation = solarElevationDegrees(for: date, latitude: latitude, longitude: longitude)
        guard elevation.isFinite else { return nil }

        let phase: SolarLightPhase
        if elevation >= 0.0 && elevation <= 6.0 {
            phase = .goldenHour
        } else if elevation >= -6.0 && elevation < 0.0 {
            phase = .blueHour
        } else if elevation > 6.0 {
            phase = .daylight
        } else {
            phase = .night
        }

        return SolarReading(elevationDegrees: elevation, phase: phase)
    }

    // MARK: - NOAA Solar Equations

    private static func solarElevationDegrees(for date: Date, latitude: Double, longitude: Double) -> Double {
        let unixSeconds = date.timeIntervalSince1970
        let julianDay = unixSeconds / 86_400.0 + 2_440_587.5
        let julianCentury = (julianDay - 2_451_545.0) / 36_525.0

        // Geometrische mittlere Sonnenlänge (Grad) und mittlere Anomalie (Grad)
        let geomMeanLongSunDeg = normalizedDegrees(
            280.46646 + julianCentury * (36_000.76983 + julianCentury * 0.0003032)
        )
        let geomMeanAnomSunDeg = 357.52911 + julianCentury * (35_999.05029 - 0.0001537 * julianCentury)
        let geomMeanAnomSunRad = radians(geomMeanAnomSunDeg)

        // Exzentrizität der Erdbahn
        let eccentEarthOrbit = 0.016708634 - julianCentury * (0.000042037 + 0.0000001267 * julianCentury)

        // Mittelpunktsgleichung der Sonne
        let sunEqOfCtr = sin(geomMeanAnomSunRad) * (1.914602 - julianCentury * (0.004817 + 0.000014 * julianCentury))
            + sin(2.0 * geomMeanAnomSunRad) * (0.019993 - 0.000101 * julianCentury)
            + sin(3.0 * geomMeanAnomSunRad) * 0.000289

        let sunTrueLongDeg = geomMeanLongSunDeg + sunEqOfCtr
        let omegaDeg = 125.04 - 1_934.136 * julianCentury
        let sunAppLongDeg = sunTrueLongDeg - 0.00569 - 0.00478 * sin(radians(omegaDeg))

        // Schiefe der Ekliptik
        let meanObliqSeconds = 21.448 - julianCentury * (46.8150 + julianCentury * (0.00059 - julianCentury * 0.001813))
        let meanObliqDeg = 23.0 + (26.0 + meanObliqSeconds / 60.0) / 60.0
        let obliqCorrDeg = meanObliqDeg + 0.00256 * cos(radians(omegaDeg))
        let obliqCorrRad = radians(obliqCorrDeg)

        // Deklination der Sonne
        let sinDecl = sin(obliqCorrRad) * sin(radians(sunAppLongDeg))
        let declRad = asin(max(-1.0, min(1.0, sinDecl)))

        // Zeitgleichung (Minuten)
        let tanHalfObliq = tan(obliqCorrRad / 2.0)
        let varY = tanHalfObliq * tanHalfObliq
        let geomMeanLongRad = radians(geomMeanLongSunDeg)
        let eqOfTimeMinutes = 4.0 * degrees(
            varY * sin(2.0 * geomMeanLongRad)
                - 2.0 * eccentEarthOrbit * sin(geomMeanAnomSunRad)
                + 4.0 * eccentEarthOrbit * varY * sin(geomMeanAnomSunRad) * cos(2.0 * geomMeanLongRad)
                - 0.5 * varY * varY * sin(4.0 * geomMeanLongRad)
                - 1.25 * eccentEarthOrbit * eccentEarthOrbit * sin(2.0 * geomMeanAnomSunRad)
        )

        // Wahre Ortszeit (Minuten seit UTC-Mitternacht + Längengrad-Versatz)
        var daySeconds = unixSeconds.truncatingRemainder(dividingBy: 86_400.0)
        if daySeconds < 0 { daySeconds += 86_400.0 }
        let utcMinutes = daySeconds / 60.0

        var trueSolarTimeMinutes = (utcMinutes + eqOfTimeMinutes + 4.0 * longitude)
            .truncatingRemainder(dividingBy: 1_440.0)
        if trueSolarTimeMinutes < 0 { trueSolarTimeMinutes += 1_440.0 }

        // Stundenwinkel (Grad)
        let hourAngleDeg: Double
        if trueSolarTimeMinutes / 4.0 < 0 {
            hourAngleDeg = trueSolarTimeMinutes / 4.0 + 180.0
        } else {
            hourAngleDeg = trueSolarTimeMinutes / 4.0 - 180.0
        }

        // Zenitwinkel & Sonnenhöhe
        let latRad = radians(latitude)
        let hourAngleRad = radians(hourAngleDeg)
        let cosZenith = max(-1.0, min(1.0,
            sin(latRad) * sin(declRad) + cos(latRad) * cos(declRad) * cos(hourAngleRad)
        ))
        let zenithDeg = degrees(acos(cosZenith))
        return 90.0 - zenithDeg
    }

    private static func normalizedDegrees(_ deg: Double) -> Double {
        let mod = deg.truncatingRemainder(dividingBy: 360.0)
        return mod >= 0 ? mod : mod + 360.0
    }

    private static func radians(_ deg: Double) -> Double {
        deg * .pi / 180.0
    }

    private static func degrees(_ rad: Double) -> Double {
        rad * 180.0 / .pi
    }
}
