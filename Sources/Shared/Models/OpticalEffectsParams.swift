import Foundation

// MARK: - HalationPreset

/// Kuratierte Intensitätsstufen für analoge Halation (CineStill-Lichthof ohne Remjet).
public enum HalationPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case off
    case subtle
    case cine

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Aus"
        case .subtle: return "Subtil"
        case .cine: return "Cine"
        }
    }

    public var intensity: Double {
        switch self {
        case .off: return 0
        case .subtle: return 35
        case .cine: return 70
        }
    }
}

// MARK: - ProMistPreset

/// Kuratierte Diffusionsstärken nach klassischer Black-Pro-Mist-Filterdichte.
public enum ProMistPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case off
    case eighth
    case quarter
    case half

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Aus"
        case .eighth: return "1/8"
        case .quarter: return "1/4"
        case .half: return "1/2"
        }
    }

    public var intensity: Double {
        switch self {
        case .off: return 0
        case .eighth: return 28
        case .quarter: return 52
        case .half: return 78
        }
    }
}

// MARK: - OpticalEffectsParams

/// Nicht-destruktive optische & analoge Objektiv-/Dunkelkammer-Effekte (0…100).
public struct OpticalEffectsParams: Codable, Hashable, Equatable, Sendable {
    public var halation: Double = 0
    public var proMist: Double = 0
    public var edgeBurn: Double = 0
    public var lightLeak: Double = 0
    public var midtoneGrain: Double = 0

    public init(
        halation: Double = 0,
        proMist: Double = 0,
        edgeBurn: Double = 0,
        lightLeak: Double = 0,
        midtoneGrain: Double = 0
    ) {
        self.halation = halation
        self.proMist = proMist
        self.edgeBurn = edgeBurn
        self.lightLeak = lightLeak
        self.midtoneGrain = midtoneGrain
    }

    public static let identity = OpticalEffectsParams()

    public var isIdentity: Bool {
        halation == 0 &&
        proMist == 0 &&
        edgeBurn == 0 &&
        lightLeak == 0 &&
        midtoneGrain == 0
    }

    // MARK: - Preset Convenience

    public var halationPreset: HalationPreset {
        get {
            HalationPreset.allCases.min {
                abs($0.intensity - halation) < abs($1.intensity - halation)
            } ?? .off
        }
        set {
            halation = newValue.intensity
        }
    }

    public var proMistPreset: ProMistPreset {
        get {
            ProMistPreset.allCases.min {
                abs($0.intensity - proMist) < abs($1.intensity - proMist)
            } ?? .off
        }
        set {
            proMist = newValue.intensity
        }
    }

    // MARK: - Vorwärtskompatibles Codable

    private enum CodingKeys: String, CodingKey {
        case halation, proMist, edgeBurn, lightLeak, midtoneGrain
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        halation = try c.decodeIfPresent(Double.self, forKey: .halation) ?? 0
        proMist = try c.decodeIfPresent(Double.self, forKey: .proMist) ?? 0
        edgeBurn = try c.decodeIfPresent(Double.self, forKey: .edgeBurn) ?? 0
        lightLeak = try c.decodeIfPresent(Double.self, forKey: .lightLeak) ?? 0
        midtoneGrain = try c.decodeIfPresent(Double.self, forKey: .midtoneGrain) ?? 0
    }
}
