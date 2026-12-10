import CoreGraphics
import Foundation

// MARK: - EditorialFinishStyle

/// Präsentations- und Editorial-Finish-Modi für die Export- und Share-Ebene
/// (bewusst nicht-destruktiv außerhalb von `Bearbeitung`).
public enum EditorialFinishStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case galleryPrint = "Gallery Print"
    case swissMonograph = "Swiss Monograph"
    case negativeGate = "Negative Gate"
    case cinemaStill = "Cinema Still 2.39:1"
    case storyBackdrop9x16 = "Story Backdrop 9:16"
    case diptych = "Editorial Diptychon"
    case contactStrip = "Magnum Contact Strip"
    case carouselSplit = "Carousel Split 4:5"
    case splitReveal = "Before / After Split"

    public var id: String { rawValue }

    public var title: String { rawValue }

    /// Ob der Modus primär für mehrere Fotos gedacht ist.
    public var supportsMultiPhoto: Bool {
        switch self {
        case .diptych, .contactStrip:
            return true
        default:
            return false
        }
    }
}

// MARK: - EditorialAspectPreset

/// Ziel-Seitenverhältnis für Editorial-Exporte und Social-Sharing.
public enum EditorialAspectPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Original"
    case ratio4x5 = "4:5 Feed"
    case ratio9x16 = "9:16 Story"
    case ratio3x2 = "3:2"
    case ratio16x9 = "16:9"
    case square1x1 = "1:1 Quadrat"
    case printPaper = "Druckformat"

    public var id: String { rawValue }

    public var title: String { rawValue }

    /// Breite / Höhe für feste Seitenverhältnisse; `nil` bei `.auto` / `.printPaper`.
    public var aspectRatio: CGFloat? {
        switch self {
        case .auto, .printPaper:
            return nil
        case .ratio4x5:
            return 4.0 / 5.0
        case .ratio9x16:
            return 9.0 / 16.0
        case .ratio3x2:
            return 3.0 / 2.0
        case .ratio16x9:
            return 16.0 / 9.0
        case .square1x1:
            return 1.0
        }
    }
}

// MARK: - EditorialFinishConfig

/// Vollständige Konfiguration für das Editorial-, Palette- und Share-Finish.
public struct EditorialFinishConfig: Codable, Hashable, Sendable {
    public var style: EditorialFinishStyle = .swissMonograph
    public var aspectPreset: EditorialAspectPreset = .auto
    public var galleryPrint: GalleryPrintConfig = GalleryPrintConfig()
    public var showColorSwatches: Bool = true
    public var swatchCount: Int = 5
    public var showSolarBadge: Bool = true
    public var showAccentDot: Bool = true
    public var barytaPaperTexture: Bool = false
    public var lookBadgeText: String = ""
    public var solarBadgeText: String = ""
    public var carouselSlideCount: Int = 3
    public var carouselIncludeRecipeCard: Bool = true
    public var contactHeroIndex: Int = 0
    public var splitRevealPosition: Double = 0.5
    public var splitRevealBeforeLabel: String = "ORIGINAL"
    public var splitRevealAfterLabel: String = "LOOK"

    public init(
        style: EditorialFinishStyle = .swissMonograph,
        aspectPreset: EditorialAspectPreset = .auto,
        galleryPrint: GalleryPrintConfig = GalleryPrintConfig(),
        showColorSwatches: Bool = true,
        swatchCount: Int = 5,
        showSolarBadge: Bool = true,
        showAccentDot: Bool = true,
        barytaPaperTexture: Bool = false,
        lookBadgeText: String = "",
        solarBadgeText: String = "",
        carouselSlideCount: Int = 3,
        carouselIncludeRecipeCard: Bool = true,
        contactHeroIndex: Int = 0,
        splitRevealPosition: Double = 0.5,
        splitRevealBeforeLabel: String = "ORIGINAL",
        splitRevealAfterLabel: String = "LOOK"
    ) {
        self.style = style
        self.aspectPreset = aspectPreset
        self.galleryPrint = galleryPrint
        self.showColorSwatches = showColorSwatches
        self.swatchCount = swatchCount
        self.showSolarBadge = showSolarBadge
        self.showAccentDot = showAccentDot
        self.barytaPaperTexture = barytaPaperTexture
        self.lookBadgeText = lookBadgeText
        self.solarBadgeText = solarBadgeText
        self.carouselSlideCount = carouselSlideCount
        self.carouselIncludeRecipeCard = carouselIncludeRecipeCard
        self.contactHeroIndex = contactHeroIndex
        self.splitRevealPosition = splitRevealPosition
        self.splitRevealBeforeLabel = splitRevealBeforeLabel
        self.splitRevealAfterLabel = splitRevealAfterLabel
    }

    private enum CodingKeys: String, CodingKey {
        case style, aspectPreset, galleryPrint, showColorSwatches, swatchCount
        case showSolarBadge, showAccentDot, barytaPaperTexture, lookBadgeText, solarBadgeText
        case carouselSlideCount, carouselIncludeRecipeCard, contactHeroIndex
        case splitRevealPosition, splitRevealBeforeLabel, splitRevealAfterLabel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        style = try c.decodeIfPresent(EditorialFinishStyle.self, forKey: .style) ?? .swissMonograph
        aspectPreset = try c.decodeIfPresent(EditorialAspectPreset.self, forKey: .aspectPreset) ?? .auto
        galleryPrint = try c.decodeIfPresent(GalleryPrintConfig.self, forKey: .galleryPrint) ?? GalleryPrintConfig()
        showColorSwatches = try c.decodeIfPresent(Bool.self, forKey: .showColorSwatches) ?? true
        swatchCount = try c.decodeIfPresent(Int.self, forKey: .swatchCount) ?? 5
        showSolarBadge = try c.decodeIfPresent(Bool.self, forKey: .showSolarBadge) ?? true
        showAccentDot = try c.decodeIfPresent(Bool.self, forKey: .showAccentDot) ?? true
        barytaPaperTexture = try c.decodeIfPresent(Bool.self, forKey: .barytaPaperTexture) ?? false
        lookBadgeText = try c.decodeIfPresent(String.self, forKey: .lookBadgeText) ?? ""
        solarBadgeText = try c.decodeIfPresent(String.self, forKey: .solarBadgeText) ?? ""
        carouselSlideCount = try c.decodeIfPresent(Int.self, forKey: .carouselSlideCount) ?? 3
        carouselIncludeRecipeCard = try c.decodeIfPresent(Bool.self, forKey: .carouselIncludeRecipeCard) ?? true
        contactHeroIndex = try c.decodeIfPresent(Int.self, forKey: .contactHeroIndex) ?? 0
        splitRevealPosition = try c.decodeIfPresent(Double.self, forKey: .splitRevealPosition) ?? 0.5
        splitRevealBeforeLabel = try c.decodeIfPresent(String.self, forKey: .splitRevealBeforeLabel) ?? "ORIGINAL"
        splitRevealAfterLabel = try c.decodeIfPresent(String.self, forKey: .splitRevealAfterLabel) ?? "LOOK"
    }
}

// MARK: - ShareSignaturePreset & ShareSignatureCatalog

/// Kuratiertes 1-Klick-Rezept aus Farb-Look, optischer Schicht und Editorial-Finish.
public struct ShareSignaturePreset: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let lookID: String?
    public let lookStaerke: Double
    public let opticalEffects: OpticalEffectsParams
    public let finishStyle: EditorialFinishStyle
    public let mattingColor: PassepartoutColor
    public let aspectPreset: EditorialAspectPreset
    public let showColorSwatches: Bool
    public let barytaPaperTexture: Bool

    public init(
        id: String,
        name: String,
        subtitle: String,
        lookID: String?,
        lookStaerke: Double,
        opticalEffects: OpticalEffectsParams,
        finishStyle: EditorialFinishStyle,
        mattingColor: PassepartoutColor,
        aspectPreset: EditorialAspectPreset,
        showColorSwatches: Bool,
        barytaPaperTexture: Bool
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.lookID = lookID
        self.lookStaerke = lookStaerke
        self.opticalEffects = opticalEffects
        self.finishStyle = finishStyle
        self.mattingColor = mattingColor
        self.aspectPreset = aspectPreset
        self.showColorSwatches = showColorSwatches
        self.barytaPaperTexture = barytaPaperTexture
    }
}

/// Feste Sammlung zeitloser Share-Signaturen. `FilmLookCatalog.alle` bleibt unverändert bei 51 Einträgen.
public enum ShareSignatureCatalog {
    public static let alle: [ShareSignaturePreset] = [
        ShareSignaturePreset(
            id: "after-hours",
            name: "After Hours",
            subtitle: "Leica Teal · Subtile Halation · Dunkle 4:5 Cinema-Karte",
            lookID: "leica-teal",
            lookStaerke: 0.80,
            opticalEffects: OpticalEffectsParams(halation: 35, proMist: 28, edgeBurn: 18),
            finishStyle: .swissMonograph,
            mattingColor: .archivalBlack,
            aspectPreset: .ratio4x5,
            showColorSwatches: true,
            barytaPaperTexture: false
        ),
        ShareSignaturePreset(
            id: "kinfolk-monograph",
            name: "Kinfolk Monograph",
            subtitle: "Nostalgic Neg. · 1/8 Pro-Mist · Warm Ivory mit Swatches",
            lookID: "fuji-nostalgic-negative",
            lookStaerke: 0.78,
            opticalEffects: OpticalEffectsParams(proMist: 28, midtoneGrain: 15),
            finishStyle: .swissMonograph,
            mattingColor: .warmIvory,
            aspectPreset: .ratio4x5,
            showColorSwatches: true,
            barytaPaperTexture: true
        ),
        ShareSignaturePreset(
            id: "wetzlar-street",
            name: "Wetzlar Street",
            subtitle: "Greg Williams S/W · Edge Burn & Mittenkorn · Negative Gate",
            lookID: "leica-greg-williams",
            lookStaerke: 0.85,
            opticalEffects: OpticalEffectsParams(edgeBurn: 32, midtoneGrain: 35),
            finishStyle: .negativeGate,
            mattingColor: .archivalBlack,
            aspectPreset: .auto,
            showColorSwatches: false,
            barytaPaperTexture: false
        ),
        ShareSignaturePreset(
            id: "magnum-baryt",
            name: "Magnum Baryt",
            subtitle: "Leica Selenium · Barytfaser-Papier · Klassischer Gallery Print",
            lookID: "leica-selenium",
            lookStaerke: 0.90,
            opticalEffects: OpticalEffectsParams(edgeBurn: 24, midtoneGrain: 22),
            finishStyle: .galleryPrint,
            mattingColor: .warmIvory,
            aspectPreset: .printPaper,
            showColorSwatches: false,
            barytaPaperTexture: true
        ),
        ShareSignaturePreset(
            id: "story-drop",
            name: "Story Drop 9:16",
            subtitle: "Leica Vivid · Highlight-Bloom · Frosted Ambient Backdrop",
            lookID: "leica-vivid",
            lookStaerke: 0.75,
            opticalEffects: OpticalEffectsParams(proMist: 28),
            finishStyle: .storyBackdrop9x16,
            mattingColor: .museumWhite,
            aspectPreset: .ratio9x16,
            showColorSwatches: true,
            barytaPaperTexture: false
        ),
        ShareSignaturePreset(
            id: "midnight-negative",
            name: "Midnight Negative",
            subtitle: "Classic Negative · Cine Halation · 2.39:1 Cinema Still",
            lookID: "fuji-classic-negative",
            lookStaerke: 0.82,
            opticalEffects: OpticalEffectsParams(halation: 50, proMist: 20, edgeBurn: 25),
            finishStyle: .cinemaStill,
            mattingColor: .archivalBlack,
            aspectPreset: .ratio16x9,
            showColorSwatches: true,
            barytaPaperTexture: false
        ),
    ]

    public static func preset(id: String) -> ShareSignaturePreset? {
        alle.first { $0.id == id }
    }
}
