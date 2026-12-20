import Foundation
import CoreGraphics

/// Grenzwerte für die Fotoanzahl im Bento- & Instagram-Studio.
enum BentoCollageLimits {
    static let minPhotos = 1
    static let minMultiPhotoStyle = 2
    static let maxPhotos = 9
    static let minCarouselSlides = 2
    static let maxCarouselSlides = 5
}

/// Übergeordnete Design-Modi des Bento- & Instagram-Studios (Einzelbild, Collagen & Carousels).
enum BentoDesignStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case bento
    case galleryFrame
    case editorialCover
    case colorSwatch
    case analog35mm
    case analog120
    case halfFrame
    case contactSheet
    case cinemaStrip
    case lookbook
    case overlayCard
    case scrapbook
    case carousel

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bento: return "Bento Grid"
        case .galleryFrame: return "EXIF Galerie"
        case .editorialCover: return "Magazin"
        case .colorSwatch: return "Farbpalette"
        case .analog35mm: return "35mm Film"
        case .analog120: return "120 Mittelformat"
        case .halfFrame: return "Half-Frame"
        case .contactSheet: return "Kontaktbogen"
        case .cinemaStrip: return "Kino-Streifen"
        case .lookbook: return "Lookbook"
        case .overlayCard: return "Bild-im-Bild"
        case .scrapbook: return "Fototisch"
        case .carousel: return "Carousel"
        }
    }

    var symbolName: String {
        switch self {
        case .bento: return "rectangle.3.group"
        case .galleryFrame: return "photo.artframe"
        case .editorialCover: return "newspaper"
        case .colorSwatch: return "paintpalette"
        case .analog35mm: return "film"
        case .analog120: return "camera.metering.center.weighted"
        case .halfFrame: return "rectangle.split.2x1"
        case .contactSheet: return "square.grid.3x3.square"
        case .cinemaStrip: return "film.stack"
        case .lookbook: return "book.pages"
        case .overlayCard: return "pip"
        case .scrapbook: return "photo.on.rectangle.angled"
        case .carousel: return "rectangle.split.3x1"
        }
    }

    var minPhotos: Int {
        switch self {
        case .contactSheet, .cinemaStrip, .scrapbook, .halfFrame, .lookbook, .overlayCard:
            return BentoCollageLimits.minMultiPhotoStyle
        default:
            return 1
        }
    }

    func isAvailable(for photoCount: Int) -> Bool {
        photoCount >= minPhotos
    }

    /// Ob der Stil eine primäre Fokus-Komposition auf Foto 0 rendert (Einzelbild-Statement).
    var isSinglePhotoFocus: Bool {
        switch self {
        case .galleryFrame, .editorialCover, .colorSwatch, .analog35mm, .analog120:
            return true
        case .bento, .halfFrame, .contactSheet, .cinemaStrip, .lookbook, .overlayCard, .scrapbook, .carousel:
            return false
        }
    }

    var isAnalogStyle: Bool {
        switch self {
        case .analog35mm, .analog120, .halfFrame, .contactSheet:
            return true
        default:
            return false
        }
    }

    var supportsThemeStrip: Bool {
        switch self {
        case .bento, .galleryFrame, .editorialCover, .colorSwatch, .lookbook, .overlayCard, .scrapbook, .carousel:
            return true
        case .analog35mm, .analog120, .halfFrame, .contactSheet, .cinemaStrip:
            return false
        }
    }

    /// Fallback-Stil, falls Fotos entfernt wurden und das aktuelle Design ≥ 2 Fotos braucht.
    var singlePhotoFallback: BentoDesignStyle {
        switch self {
        case .contactSheet, .halfFrame: return .analog35mm
        case .lookbook: return .editorialCover
        case .cinemaStrip, .scrapbook, .overlayCard: return .galleryFrame
        default: return self
        }
    }
}

/// Abstands-Voreinstellung für Bento- und Galerie-Layouts.
enum BentoSpacingPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case compact
    case standard
    case gallery

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .compact: return "Eng"
        case .standard: return "Standard"
        case .gallery: return "Galerie"
        }
    }

    var gapMultiplier: CGFloat {
        switch self {
        case .compact: return 0.58
        case .standard: return 1.0
        case .gallery: return 1.55
        }
    }

    var paddingMultiplier: CGFloat {
        switch self {
        case .compact: return 0.72
        case .standard: return 1.0
        case .gallery: return 1.45
        }
    }
}

/// Kuratierte Film-Emulsionen für realistische Analog-Film-Rahmen.
enum AnalogFilmStock: String, CaseIterable, Identifiable, Codable, Sendable {
    case portra400
    case gold200
    case triX400
    case cinestill800

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .portra400: return "Portrait 400"
        case .gold200: return "Amber 200"
        case .triX400: return "Silver 400"
        case .cinestill800: return "Tungsten 800"
        }
    }

    var edgeBrandText: String {
        switch self {
        case .portra400: return "POCKET COLOR 400"
        case .gold200: return "POCKET AMBER 200"
        case .triX400: return "POCKET MONO 400"
        case .cinestill800: return "POCKET NIGHT 800"
        }
    }

    var mediumFormatEdgeText: String {
        switch self {
        case .portra400: return "COLOR 400  120"
        case .gold200: return "AMBER 200  120"
        case .triX400: return "MONO 400  120"
        case .cinestill800: return "NIGHT 800  120"
        }
    }

    /// Realistische Filmträger-Dichte (nie digitales #000000).
    var carrierBaseRGB: BentoRGB {
        switch self {
        case .portra400:    return BentoRGB(r: 0.067, g: 0.059, b: 0.055) // #110F0E
        case .gold200:      return BentoRGB(r: 0.070, g: 0.058, b: 0.048) // #120F0C
        case .triX400:      return BentoRGB(r: 0.075, g: 0.078, b: 0.082) // #131415
        case .cinestill800: return BentoRGB(r: 0.059, g: 0.067, b: 0.078) // #0F1114
        }
    }

    /// Optisch in die Emulsion belichteter Randcode.
    var edgeMarkingRGB: BentoRGB {
        switch self {
        case .portra400:    return BentoRGB(r: 0.784, g: 0.478, b: 0.196) // #C87A32 Amber
        case .gold200:      return BentoRGB(r: 0.860, g: 0.590, b: 0.210) // #DB9636 Gold-Amber
        case .triX400:      return BentoRGB(r: 0.722, g: 0.706, b: 0.667) // #B8B4AA Silber-Grau
        case .cinestill800: return BentoRGB(r: 0.831, g: 0.502, b: 0.227) // #D4803A Warm-Amber
        }
    }

    /// Halation-Lichtfarbe bei hellen Bildkanten.
    var halationRGB: BentoRGB {
        switch self {
        case .portra400:    return BentoRGB(r: 0.96, g: 0.46, b: 0.24)
        case .gold200:      return BentoRGB(r: 0.98, g: 0.56, b: 0.22)
        case .triX400:      return BentoRGB(r: 0.85, g: 0.85, b: 0.82)
        case .cinestill800: return BentoRGB(r: 0.98, g: 0.24, b: 0.16)
        }
    }

    var halationStrength: Double {
        switch self {
        case .portra400: return 0.34
        case .gold200: return 0.30
        case .triX400: return 0.18
        case .cinestill800: return 0.58
        }
    }

    var isMonochrome: Bool {
        self == .triX400
    }
}

/// Einheitliches Korn- & Schwarzpunkt-Finish über Foto + Filmrand gemeinsam.
enum AnalogFilmFinish: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case subtle
    case analog

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "Aus"
        case .subtle: return "Subtil"
        case .analog: return "Analog"
        }
    }

    var grainAmount: Double {
        switch self {
        case .off: return 0.0
        case .subtle: return 0.028
        case .analog: return 0.062
        }
    }

    var blackLift: Double {
        switch self {
        case .off: return 0.0
        case .subtle: return 0.024
        case .analog: return 0.048
        }
    }
}

/// Manueller Ausschnitt-Versatz und Zoom je Foto-ID (normalisiert in -1...1).
struct BentoSlotCrop: Equatable, Hashable, Codable, Sendable {
    var offsetX: Double
    var offsetY: Double
    var zoom: Double

    static let identity = BentoSlotCrop(offsetX: 0, offsetY: 0, zoom: 1.0)

    init(offsetX: Double = 0, offsetY: Double = 0, zoom: Double = 1.0) {
        self.offsetX = Self.clampOffset(offsetX)
        self.offsetY = Self.clampOffset(offsetY)
        self.zoom = Self.clampZoom(zoom)
    }

    var isIdentity: Bool {
        abs(offsetX) < 0.001 && abs(offsetY) < 0.001 && abs(zoom - 1.0) < 0.001
    }

    static func clampOffset(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1.0, max(-1.0, value))
    }

    static func clampZoom(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(2.5, max(1.0, value))
    }
}

/// Dynamische Farbpalette für das Theme „Aus Fotos".
struct BentoAdaptivePalette: Equatable, Hashable, Sendable {
    let background: BentoRGB
    let title: BentoRGB
    let meta: BentoRGB
    let accent: BentoRGB
}

/// Ziel-Seitenverhältnis der fertigen Bento-Collage.
enum BentoCollageAspect: String, CaseIterable, Identifiable, Codable, Sendable {
    case portrait4x5 = "4:5"
    case square1x1 = "1:1"
    case landscape16x9 = "16:9"
    case story9x16 = "9:16"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .portrait4x5: return "4:5 Hoch"
        case .square1x1: return "1:1 Quadrat"
        case .landscape16x9: return "16:9 Quer"
        case .story9x16: return "9:16 Story"
        }
    }

    var shortLabel: String { rawValue }

    var symbolName: String {
        switch self {
        case .portrait4x5: return "rectangle.portrait"
        case .square1x1: return "square"
        case .landscape16x9: return "rectangle"
        case .story9x16: return "iphone"
        }
    }

    /// Breite / Höhe
    var ratio: CGFloat {
        switch self {
        case .portrait4x5: return 4.0 / 5.0
        case .square1x1: return 1.0
        case .landscape16x9: return 16.0 / 9.0
        case .story9x16: return 9.0 / 16.0
        }
    }

    /// Berechnet die Pixelgröße so, dass die längere Kante `maxDimension` entspricht (gerade Ganzzahlen).
    func canvasSize(maxDimension: CGFloat) -> CGSize {
        let clamped = max(120, maxDimension)
        let r = ratio
        let rawW: CGFloat
        let rawH: CGFloat
        if r >= 1.0 {
            rawW = clamped
            rawH = clamped / r
        } else {
            rawH = clamped
            rawW = clamped * r
        }
        let evenW = max(2, Int(round(rawW / 2.0)) * 2)
        let evenH = max(2, Int(round(rawH / 2.0)) * 2)
        return CGSize(width: CGFloat(evenW), height: CGFloat(evenH))
    }
}

/// Position des Titel-/Metadaten-Kopfbereichs.
enum BentoHeaderPosition: String, Codable, Sendable {
    case top
    case bottom
}

/// Typografische Ausrichtung des Kopfbereichs.
enum BentoHeaderStyle: String, Equatable, Hashable, Codable, Sendable {
    case left
    case centered
    case split
    case editorialLarge
}

/// Farb-Tupel (0...1) für plattformneutrales CoreGraphics-Rendering.
struct BentoRGB: Equatable, Hashable, Sendable {
    let r: Double
    let g: Double
    let b: Double
    var a: Double = 1.0
}

/// Kuratierte Design-Vorlagen für Bento-Collagen.
enum BentoCollageTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case editorial
    case postcard
    case cinema
    case clean
    case retroPrint
    case sage
    case terracotta
    case navy
    case brutalist
    case adaptive
    case adaptiveDark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .editorial: return "Editorial"
        case .postcard: return "Postkarte"
        case .cinema: return "Kino Dunkel"
        case .clean: return "Clean Bento"
        case .retroPrint: return "Retro Print"
        case .sage: return "Salbei"
        case .terracotta: return "Sand"
        case .navy: return "Nachtblau"
        case .brutalist: return "Brutalist"
        case .adaptive: return "Aus Fotos"
        case .adaptiveDark: return "Aus Fotos Dunkel"
        }
    }

    var headerPosition: BentoHeaderPosition {
        switch self {
        case .editorial, .cinema, .clean, .sage, .navy, .brutalist, .adaptive, .adaptiveDark:
            return .top
        case .postcard, .retroPrint, .terracotta:
            return .bottom
        }
    }

    var headerStyle: BentoHeaderStyle {
        switch self {
        case .editorial, .adaptiveDark:
            return .editorialLarge
        case .postcard, .sage, .navy:
            return .centered
        case .cinema, .retroPrint, .terracotta, .brutalist:
            return .split
        case .clean, .adaptive:
            return .left
        }
    }

    var backgroundRGB: BentoRGB {
        switch self {
        case .editorial:    return BentoRGB(r: 0.969, g: 0.957, b: 0.933) // #F7F4EE
        case .postcard:     return BentoRGB(r: 0.980, g: 0.965, b: 0.933) // #FAF6EE
        case .cinema:       return BentoRGB(r: 0.055, g: 0.063, b: 0.078) // #0E1014
        case .clean:        return BentoRGB(r: 0.961, g: 0.965, b: 0.973) // #F5F6F8
        case .retroPrint:   return BentoRGB(r: 0.106, g: 0.098, b: 0.090) // #1B1917
        case .sage:         return BentoRGB(r: 0.902, g: 0.925, b: 0.902) // #E6ECE6
        case .terracotta:   return BentoRGB(r: 0.937, g: 0.890, b: 0.835) // #EFE3D5
        case .navy:         return BentoRGB(r: 0.063, g: 0.106, b: 0.180) // #101B2E
        case .brutalist:    return BentoRGB(r: 0.957, g: 0.957, b: 0.941) // #F4F4F0
        case .adaptive:     return BentoRGB(r: 0.949, g: 0.941, b: 0.925) // Fallback bis Analyse vorliegt
        case .adaptiveDark: return BentoRGB(r: 0.075, g: 0.078, b: 0.088) // Dunkler Fallback
        }
    }

    var titleRGB: BentoRGB {
        switch self {
        case .editorial:    return BentoRGB(r: 0.118, g: 0.114, b: 0.106)
        case .postcard:     return BentoRGB(r: 0.141, g: 0.129, b: 0.114)
        case .cinema:       return BentoRGB(r: 0.957, g: 0.953, b: 0.937)
        case .clean:        return BentoRGB(r: 0.094, g: 0.102, b: 0.122)
        case .retroPrint:   return BentoRGB(r: 0.965, g: 0.953, b: 0.929)
        case .sage:         return BentoRGB(r: 0.090, g: 0.141, b: 0.110)
        case .terracotta:   return BentoRGB(r: 0.169, g: 0.106, b: 0.078)
        case .navy:         return BentoRGB(r: 0.957, g: 0.945, b: 0.918)
        case .brutalist:    return BentoRGB(r: 0.047, g: 0.047, b: 0.047)
        case .adaptive:     return BentoRGB(r: 0.110, g: 0.106, b: 0.102)
        case .adaptiveDark: return BentoRGB(r: 0.957, g: 0.953, b: 0.937)
        }
    }

    var metaRGB: BentoRGB {
        switch self {
        case .editorial:    return BentoRGB(r: 0.420, g: 0.400, b: 0.373)
        case .postcard:     return BentoRGB(r: 0.451, g: 0.420, b: 0.384)
        case .cinema:       return BentoRGB(r: 0.659, g: 0.678, b: 0.714)
        case .clean:        return BentoRGB(r: 0.412, g: 0.435, b: 0.482)
        case .retroPrint:   return BentoRGB(r: 0.741, g: 0.714, b: 0.675)
        case .sage:         return BentoRGB(r: 0.298, g: 0.369, b: 0.322)
        case .terracotta:   return BentoRGB(r: 0.431, g: 0.322, b: 0.271)
        case .navy:         return BentoRGB(r: 0.612, g: 0.690, b: 0.800)
        case .brutalist:    return BentoRGB(r: 0.227, g: 0.227, b: 0.227)
        case .adaptive:     return BentoRGB(r: 0.390, g: 0.380, b: 0.365)
        case .adaptiveDark: return BentoRGB(r: 0.680, g: 0.690, b: 0.710)
        }
    }

    var accentRGB: BentoRGB {
        switch self {
        case .editorial:    return BentoRGB(r: 0.710, g: 0.333, b: 0.220)
        case .postcard:     return BentoRGB(r: 0.169, g: 0.369, b: 0.490)
        case .cinema:       return BentoRGB(r: 0.922, g: 0.761, b: 0.455)
        case .clean:        return BentoRGB(r: 1.000, g: 0.239, b: 0.467) // Koralle #FF3D77
        case .retroPrint:   return BentoRGB(r: 0.984, g: 0.976, b: 0.961) // #FBF9F5
        case .sage:         return BentoRGB(r: 0.204, g: 0.420, b: 0.310)
        case .terracotta:   return BentoRGB(r: 0.722, g: 0.290, b: 0.180)
        case .navy:         return BentoRGB(r: 0.902, g: 0.722, b: 0.361)
        case .brutalist:    return BentoRGB(r: 0.878, g: 0.180, b: 0.141)
        case .adaptive:     return BentoRGB(r: 0.710, g: 0.333, b: 0.220)
        case .adaptiveDark: return BentoRGB(r: 0.922, g: 0.720, b: 0.420)
        }
    }

    /// Relativer Eckenradius bezogen auf die kürzere Canvas-Seite.
    var tileCornerRadiusRatio: CGFloat {
        switch self {
        case .editorial:    return 0.012
        case .postcard:     return 0.010
        case .cinema:       return 0.014
        case .clean:        return 0.022
        case .retroPrint:   return 0.004
        case .sage:         return 0.014
        case .terracotta:   return 0.012
        case .navy:         return 0.014
        case .brutalist:    return 0.0
        case .adaptive:     return 0.016
        case .adaptiveDark: return 0.016
        }
    }

    /// Relativer Abstand zwischen den Kacheln bezogen auf die kürzere Canvas-Seite.
    var tileGapRatio: CGFloat {
        switch self {
        case .editorial:    return 0.011
        case .postcard:     return 0.012
        case .cinema:       return 0.010
        case .clean:        return 0.016
        case .retroPrint:   return 0.015
        case .sage:         return 0.013
        case .terracotta:   return 0.012
        case .navy:         return 0.011
        case .brutalist:    return 0.014
        case .adaptive:     return 0.013
        case .adaptiveDark: return 0.012
        }
    }

    /// Relativer Außenabstand bezogen auf die kürzere Canvas-Seite.
    var outerPaddingRatio: CGFloat {
        switch self {
        case .editorial:    return 0.046
        case .postcard:     return 0.052
        case .cinema:       return 0.036
        case .clean:        return 0.044
        case .retroPrint:   return 0.046
        case .sage:         return 0.048
        case .terracotta:   return 0.050
        case .navy:         return 0.044
        case .brutalist:    return 0.042
        case .adaptive:     return 0.048
        case .adaptiveDark: return 0.046
        }
    }

    var drawsPolaroidFrame: Bool { self == .retroPrint }
    var drawsHairline: Bool { self == .cinema || self == .navy || self == .adaptiveDark }
    var drawsBrutalistBorder: Bool { self == .brutalist }
    var drawsTileShadow: Bool { self == .postcard || self == .clean || self == .sage || self == .terracotta || self == .adaptive }
    var drawsEditorialRule: Bool { self == .editorial || self == .postcard || self == .sage || self == .terracotta || self == .adaptive }
    var drawsAccentDot: Bool { self == .clean || self == .adaptive || self == .adaptiveDark }
    var uppercaseMeta: Bool { self == .editorial || self == .retroPrint || self == .brutalist }
    var isDark: Bool { self == .cinema || self == .retroPrint || self == .navy || self == .adaptiveDark }
    var isAdaptive: Bool { self == .adaptive || self == .adaptiveDark }

    var titleFontName: String {
        switch self {
        case .editorial, .postcard, .sage, .terracotta, .navy, .adaptive:
            return "Georgia-Bold"
        case .cinema, .adaptiveDark:
            return "HelveticaNeue-Medium"
        case .clean:
            return "HelveticaNeue-Bold"
        case .retroPrint, .brutalist:
            return "Menlo-Bold"
        }
    }

    var metaFontName: String {
        switch self {
        case .editorial, .postcard, .sage, .terracotta, .navy, .adaptive:
            return "HelveticaNeue"
        case .cinema, .adaptiveDark:
            return "HelveticaNeue-Light"
        case .clean:
            return "HelveticaNeue-Medium"
        case .retroPrint, .brutalist:
            return "Menlo-Regular"
        }
    }

    func resolvedPalette(
        adaptive: BentoAdaptivePalette?,
        adaptiveDark: BentoAdaptivePalette? = nil
    ) -> BentoAdaptivePalette {
        if self == .adaptiveDark, let adaptiveDark {
            return adaptiveDark
        }
        if self == .adaptive, let adaptive {
            return adaptive
        }
        return BentoAdaptivePalette(
            background: backgroundRGB,
            title: titleRGB,
            meta: metaRGB,
            accent: accentRGB
        )
    }
}

/// Bearbeitbare Text- und Anzeige-Metadaten der Bento-Collage.
struct BentoCollageMetadata: Equatable, Hashable, Codable, Sendable {
    var title: String = ""
    var subtitle: String = ""
    var location: String = ""
    var dateText: String = ""
    var showTitle: Bool = true
    var showLocation: Bool = true
    var showDate: Bool = true
    var showExif: Bool = true
    var showDateStamp: Bool = false
    var showDepthTitle: Bool = true
    var showMapTile: Bool = false

    init(
        title: String = "",
        subtitle: String = "",
        location: String = "",
        dateText: String = "",
        showTitle: Bool = true,
        showLocation: Bool = true,
        showDate: Bool = true,
        showExif: Bool = true,
        showDateStamp: Bool = false,
        showDepthTitle: Bool = true,
        showMapTile: Bool = false
    ) {
        self.title = title
        self.subtitle = subtitle
        self.location = location
        self.dateText = dateText
        self.showTitle = showTitle
        self.showLocation = showLocation
        self.showDate = showDate
        self.showExif = showExif
        self.showDateStamp = showDateStamp
        self.showDepthTitle = showDepthTitle
        self.showMapTile = showMapTile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        location = try c.decodeIfPresent(String.self, forKey: .location) ?? ""
        dateText = try c.decodeIfPresent(String.self, forKey: .dateText) ?? ""
        showTitle = try c.decodeIfPresent(Bool.self, forKey: .showTitle) ?? true
        showLocation = try c.decodeIfPresent(Bool.self, forKey: .showLocation) ?? true
        showDate = try c.decodeIfPresent(Bool.self, forKey: .showDate) ?? true
        showExif = try c.decodeIfPresent(Bool.self, forKey: .showExif) ?? true
        showDateStamp = try c.decodeIfPresent(Bool.self, forKey: .showDateStamp) ?? false
        showDepthTitle = try c.decodeIfPresent(Bool.self, forKey: .showDepthTitle) ?? true
        showMapTile = try c.decodeIfPresent(Bool.self, forKey: .showMapTile) ?? false
    }

    var effectiveTitle: String {
        guard showTitle else { return "" }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveSubtitle: String {
        subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveLocation: String {
        guard showLocation else { return "" }
        return location.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveDate: String {
        guard showDate else { return "" }
        return dateText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveMetaLine: String {
        let parts = [effectiveLocation, effectiveDate].filter { !$0.isEmpty }
        return parts.joined(separator: "  ·  ")
    }

    var hasVisibleHeader: Bool {
        !effectiveTitle.isEmpty || !effectiveMetaLine.isEmpty
    }
}

/// Vollständige Render-Konfiguration des Bento- & Instagram-Studios.
struct BentoCollageConfig: Equatable, Hashable, Codable, Sendable {
    var style: BentoDesignStyle = .bento
    var theme: BentoCollageTheme = .editorial
    var aspect: BentoCollageAspect = .portrait4x5
    var spacing: BentoSpacingPreset = .standard
    var filmStock: AnalogFilmStock = .portra400
    var filmFinish: AnalogFilmFinish = .subtle
    var carouselSlides: Int = 3
    var slotCrops: [String: BentoSlotCrop] = [:]
    var metadata: BentoCollageMetadata = BentoCollageMetadata()
    var layoutVariant: Int = 0

    init(
        style: BentoDesignStyle = .bento,
        theme: BentoCollageTheme = .editorial,
        aspect: BentoCollageAspect = .portrait4x5,
        spacing: BentoSpacingPreset = .standard,
        filmStock: AnalogFilmStock = .portra400,
        filmFinish: AnalogFilmFinish = .subtle,
        carouselSlides: Int = 3,
        slotCrops: [String: BentoSlotCrop] = [:],
        metadata: BentoCollageMetadata = BentoCollageMetadata(),
        layoutVariant: Int = 0
    ) {
        self.style = style
        self.theme = theme
        self.aspect = aspect
        self.spacing = spacing
        self.filmStock = filmStock
        self.filmFinish = filmFinish
        self.carouselSlides = min(BentoCollageLimits.maxCarouselSlides, max(BentoCollageLimits.minCarouselSlides, carouselSlides))
        self.slotCrops = slotCrops
        self.metadata = metadata
        self.layoutVariant = layoutVariant
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        style = try c.decodeIfPresent(BentoDesignStyle.self, forKey: .style) ?? .bento
        theme = try c.decodeIfPresent(BentoCollageTheme.self, forKey: .theme) ?? .editorial
        aspect = try c.decodeIfPresent(BentoCollageAspect.self, forKey: .aspect) ?? .portrait4x5
        spacing = try c.decodeIfPresent(BentoSpacingPreset.self, forKey: .spacing) ?? .standard
        filmStock = try c.decodeIfPresent(AnalogFilmStock.self, forKey: .filmStock) ?? .portra400
        filmFinish = try c.decodeIfPresent(AnalogFilmFinish.self, forKey: .filmFinish) ?? .subtle
        let rawSlides = try c.decodeIfPresent(Int.self, forKey: .carouselSlides) ?? 3
        carouselSlides = min(BentoCollageLimits.maxCarouselSlides, max(BentoCollageLimits.minCarouselSlides, rawSlides))
        slotCrops = try c.decodeIfPresent([String: BentoSlotCrop].self, forKey: .slotCrops) ?? [:]
        metadata = try c.decodeIfPresent(BentoCollageMetadata.self, forKey: .metadata) ?? BentoCollageMetadata()
        layoutVariant = try c.decodeIfPresent(Int.self, forKey: .layoutVariant) ?? 0
    }
}

/// Plattformneutrale Foto-Eingabe für Metadaten-Extraktion, Layout, EXIF-Typografie und Rendering.
///
/// Bewusst ohne Abhängigkeit zu `Asset.swift` oder `SwiftData`, damit auch die
/// schlanke iMessage-Extension diesen Wertetyp ohne Ballast nutzen kann.
struct BentoPhotoInput: Identifiable, Hashable, Sendable {
    let id: String
    let aspectRatio: CGFloat
    let city: String?
    let state: String?
    let country: String?
    let localDateTime: String?
    let fileCreatedAt: String
    let cameraMake: String?
    let cameraModel: String?
    let lensModel: String?
    let focalLength: Double?
    let fNumber: Double?
    let exposureTime: String?
    let iso: Double?
    let latitude: Double?
    let longitude: Double?

    init(
        id: String,
        aspectRatio: CGFloat = 1.0,
        city: String? = nil,
        state: String? = nil,
        country: String? = nil,
        localDateTime: String? = nil,
        fileCreatedAt: String = "",
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        focalLength: Double? = nil,
        fNumber: Double? = nil,
        exposureTime: String? = nil,
        iso: Double? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil
    ) {
        self.id = id
        self.aspectRatio = (aspectRatio.isFinite && aspectRatio > 0.05) ? aspectRatio : 1.0
        self.city = city
        self.state = state
        self.country = country
        self.localDateTime = localDateTime
        self.fileCreatedAt = fileCreatedAt
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.fNumber = fNumber
        self.exposureTime = exposureTime
        self.iso = iso
        self.latitude = latitude
        self.longitude = longitude
    }

    var hasCoordinate: Bool {
        guard let latitude, let longitude else { return false }
        return latitude.isFinite && longitude.isFinite && !(abs(latitude) < 0.0001 && abs(longitude) < 0.0001)
    }

    /// Formatierte Kamera- & Objektivzeile, z. B. "FUJIFILM X100VI · 23mm F2" oder "iPhone 16 Pro".
    var formattedCameraLine: String {
        let model = cameraModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let make = cameraMake?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var body = model
        if !make.isEmpty && !model.isEmpty && !model.localizedCaseInsensitiveContains(make) {
            body = "\(make) \(model)"
        } else if body.isEmpty {
            body = make
        }
        let lens = lensModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !lens.isEmpty && !body.isEmpty && !lens.localizedCaseInsensitiveContains(body) {
            return "\(body)  ·  \(lens)"
        }
        return !body.isEmpty ? body : lens
    }

    /// Formatierte Belichtungsdaten, z. B. "35mm · f/2.0 · 1/500s · ISO 160".
    var formattedExposureLine: String {
        var parts: [String] = []
        if let focalLength, focalLength.isFinite, focalLength > 0 {
            parts.append("\(Int(round(focalLength)))mm")
        }
        if let fNumber, fNumber.isFinite, fNumber > 0 {
            let formatted = fNumber.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "f/%.0f", fNumber)
                : String(format: "f/%.1f", fNumber)
            parts.append(formatted)
        }
        if let exposureTime, !exposureTime.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let clean = exposureTime.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(clean.hasSuffix("s") ? clean : "\(clean)s")
        }
        if let iso, iso.isFinite, iso > 0 {
            parts.append("ISO \(Int(round(iso)))")
        }
        return parts.joined(separator: "  ·  ")
    }

    /// Kompakte Koordinaten-Angabe im DMS-Format, z. B. "53°33'N 9°59'E".
    var formattedCoordinates: String? {
        guard hasCoordinate, let latitude, let longitude else { return nil }
        return "\(Self.dms(latitude, pos: "N", neg: "S")) \(Self.dms(longitude, pos: "E", neg: "W"))"
    }

    /// Klassischer Quartz-Datumsstempel (`'26 11 26`) aus `localDateTime` oder `fileCreatedAt`.
    var quartzDateStampText: String? {
        let raw = (localDateTime?.count ?? 0) >= 10 ? localDateTime! : fileCreatedAt
        guard raw.count >= 10 else { return nil }
        let parts = raw.prefix(10).split(separator: "-")
        guard parts.count == 3, parts[0].count == 4 else { return nil }
        let yy = String(parts[0].suffix(2))
        let mm = String(parts[1])
        let dd = String(parts[2])
        return "'\(yy) \(mm) \(dd)"
    }

    private static func dms(_ value: Double, pos: String, neg: String) -> String {
        let hemi = value >= 0 ? pos : neg
        let absVal = abs(value)
        let deg = Int(absVal)
        let min = Int((absVal - Double(deg)) * 60.0)
        return String(format: "%d°%02d'%@", deg, min, hemi)
    }

    /// Berechnet das orientierungskorrigierte Seitenverhältnis aus Breite, Höhe und EXIF-Orientierung.
    static func normalizedAspectRatio(width: Int?, height: Int?, orientation: Int?) -> CGFloat {
        guard let width, let height, width > 0, height > 0 else { return 1.0 }
        let swapsAxes = (orientation ?? 1) >= 5 && (orientation ?? 1) <= 8
        let effectiveW = CGFloat(swapsAxes ? height : width)
        let effectiveH = CGFloat(swapsAxes ? width : height)
        let ratio = effectiveW / max(1.0, effectiveH)
        return (ratio.isFinite && ratio > 0.05) ? ratio : 1.0
    }
}
