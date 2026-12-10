import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import Foundation

// MARK: - OpticalEffectsRenderer

/// Plattformneutraler CoreImage-Renderer für optische & Dunkelkammer-Effekte (`OpticalEffectsParams`).
///
/// Teilt sich bewusst in zwei Stufen:
/// - `applyPreClamp`: Halation & Black-Pro-Mist arbeiten **vor** Color-Cubes/Film-Look,
///   damit Extended-Range-Spitzlichter (`> 1.0` aus dem RAW-Dekoder) physikalisch mitwirken.
/// - `applyPostLook`: Edge-Burn, Light Leak und tonwertabhängiges Mittelton-Korn liegen
///   **nach** dem Film-Look als organischer Abschluss der Kette.
public enum OpticalEffectsRenderer {

    // MARK: - Pre-Clamp Stage (Halation & Pro-Mist)

    /// Wendet optische Highlight-Effekte (Halation, Black-Pro-Mist) vor den Color-Cubes an.
    public static func applyPreClamp(
        to image: CIImage,
        params: OpticalEffectsParams,
        scale: CGFloat
    ) -> CIImage {
        guard params.halation > 0 || params.proMist > 0 else { return image }
        guard !image.extent.isEmpty else { return image }

        var img = image
        let safeScale = max(0.05, scale)

        if params.halation > 0 {
            img = applyHalation(to: img, strength: params.halation, scale: safeScale)
        }
        if params.proMist > 0 {
            img = applyProMist(to: img, strength: params.proMist, scale: safeScale)
        }

        return img
    }

    // MARK: - Post-Look Stage (Edge Burn, Light Leak, Midtone Grain)

    /// Wendet Dunkelkammer-Abschlusseffekte (Edge Burn, Light Leak, Mittelton-Korn) nach dem Look an.
    public static func applyPostLook(
        to image: CIImage,
        params: OpticalEffectsParams,
        scale: CGFloat
    ) -> CIImage {
        guard params.edgeBurn > 0 || params.midtoneGrain > 0 || params.lightLeak > 0 else {
            return image
        }
        guard !image.extent.isEmpty else { return image }

        var img = image
        let safeScale = max(0.05, scale)

        if params.edgeBurn > 0 {
            img = applyEdgeBurn(to: img, strength: params.edgeBurn)
        }
        if params.lightLeak > 0 {
            img = applyLightLeak(to: img, strength: params.lightLeak)
        }
        if params.midtoneGrain > 0 {
            img = applyMidtoneGrain(to: img, strength: params.midtoneGrain, scale: safeScale)
        }

        return img
    }

    // MARK: - True-Physics Halation

    private static func applyHalation(
        to image: CIImage,
        strength: Double,
        scale: CGFloat
    ) -> CIImage {
        let norm = min(1.0, max(0.0, strength / 100.0))
        guard norm > 0 else { return image }
        let extent = image.extent

        // 1. Echte Spitzlichter oberhalb ~0.78 isolieren; Extended-Range-Werte > 1.0 bleiben
        //    proportional stärker erhalten (Obergrenze 3.0 statt Hart-Clamp auf 1.0).
        let threshold: CGFloat = 0.78
        let gain: CGFloat = 1.0 / (1.0 - threshold)
        let isolate = CIFilter.colorMatrix()
        isolate.inputImage = image
        isolate.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        isolate.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
        isolate.bVector = CIVector(x: 0, y: 0, z: gain, w: 0)
        isolate.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        isolate.biasVector = CIVector(x: -threshold * gain, y: -threshold * gain, z: -threshold * gain, w: 0)
        guard let shifted = isolate.outputImage else { return image }

        let clamp = CIFilter.colorClamp()
        clamp.inputImage = shifted
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp.maxComponents = CIVector(x: 3.0, y: 3.0, z: 3.0, w: 1.0)
        guard let highlights = clamp.outputImage else { return image }

        // 2. Warmes CineStill-Rot-Orange aus der Spitzlicht-Energie bilden
        let colorize = CIFilter.colorMatrix()
        colorize.inputImage = highlights
        colorize.rVector = CIVector(x: 0.72, y: 0.24, z: 0.04, w: 0)
        colorize.gVector = CIVector(x: 0.14, y: 0.05, z: 0.01, w: 0)
        colorize.bVector = CIVector(x: 0.02, y: 0.01, z: 0.00, w: 0)
        colorize.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let warmHighlights = colorize.outputImage?.clampedToExtent() else { return image }

        // 3. Zweistufiger Gaussian-Blur: enger Kern + weiter Hof (auf Rendermaßstab skaliert)
        let tightBlur = CIFilter.gaussianBlur()
        tightBlur.inputImage = warmHighlights
        tightBlur.radius = Float(max(1.0, (3.5 + 5.5 * norm) * Double(scale)))

        let wideBlur = CIFilter.gaussianBlur()
        wideBlur.inputImage = warmHighlights
        wideBlur.radius = Float(max(2.0, (14.0 + 24.0 * norm) * Double(scale)))

        guard let tightOut = tightBlur.outputImage?.cropped(to: extent),
              let wideOut = wideBlur.outputImage?.cropped(to: extent) else {
            return image
        }

        // Engen Kern (55 %) und weiten Hof (45 %) kombinieren, „Cap at Subtle“ gegen Ausfressen
        let tightWeighted = scaleRGB(tightOut, factor: CGFloat(0.55 * 0.42 * norm))
        let wideWeighted = scaleRGB(wideOut, factor: CGFloat(0.45 * 0.42 * norm))

        let combine = CIFilter.additionCompositing()
        combine.inputImage = tightWeighted
        combine.backgroundImage = wideWeighted
        guard let combinedGlow = combine.outputImage?.cropped(to: extent) else { return image }

        // Kernschärfe schützen: Glow sanft deckeln, bevor er per Screen auf das Bild gemischt wird
        let cap = CIFilter.colorClamp()
        cap.inputImage = combinedGlow
        cap.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        cap.maxComponents = CIVector(x: 0.65, y: 0.65, z: 0.65, w: 1.0)
        guard let cappedGlow = cap.outputImage else { return image }

        let screen = CIFilter.screenBlendMode()
        screen.inputImage = cappedGlow
        screen.backgroundImage = image
        return (screen.outputImage ?? image).cropped(to: extent)
    }

    // MARK: - Black-Pro-Mist / Highlight-Diffusion

    private static func applyProMist(
        to image: CIImage,
        strength: Double,
        scale: CGFloat
    ) -> CIImage {
        let norm = min(1.0, max(0.0, strength / 100.0))
        guard norm > 0 else { return image }
        let extent = image.extent

        // 1. Obere ~25 % Luminanz isolieren (Schwellenwert ~0.75)
        let threshold: CGFloat = 0.75
        let gain: CGFloat = 1.0 / (1.0 - threshold)
        let isolate = CIFilter.colorMatrix()
        isolate.inputImage = image
        isolate.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        isolate.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
        isolate.bVector = CIVector(x: 0, y: 0, z: gain, w: 0)
        isolate.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        isolate.biasVector = CIVector(x: -threshold * gain, y: -threshold * gain, z: -threshold * gain, w: 0)
        guard let shifted = isolate.outputImage else { return image }

        let clamp = CIFilter.colorClamp()
        clamp.inputImage = shifted
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clamp.maxComponents = CIVector(x: 2.0, y: 2.0, z: 2.0, w: 1.0)
        guard let highlights = clamp.outputImage?.clampedToExtent() else { return image }

        // 2. Gestaffelte weiche Diffusion (naher Lichtschleier + weiter Bloom)
        let nearBlur = CIFilter.gaussianBlur()
        nearBlur.inputImage = highlights
        nearBlur.radius = Float(max(1.5, (5.0 + 7.0 * norm) * Double(scale)))

        let farBlur = CIFilter.gaussianBlur()
        farBlur.inputImage = highlights
        farBlur.radius = Float(max(3.0, (18.0 + 26.0 * norm) * Double(scale)))

        guard let nearOut = nearBlur.outputImage?.cropped(to: extent),
              let farOut = farBlur.outputImage?.cropped(to: extent) else {
            return image
        }

        let nearWeighted = scaleRGB(nearOut, factor: CGFloat(0.50 * 0.34 * norm))
        let farWeighted = scaleRGB(farOut, factor: CGFloat(0.50 * 0.34 * norm))

        let add = CIFilter.additionCompositing()
        add.inputImage = nearWeighted
        add.backgroundImage = farWeighted
        guard let bloom = add.outputImage?.cropped(to: extent) else { return image }

        // 3. Sanftes Screen-Blending
        let screen = CIFilter.screenBlendMode()
        screen.inputImage = bloom
        screen.backgroundImage = image
        var result = (screen.outputImage ?? image).cropped(to: extent)

        // 4. Minimaler Tiefen-Kontrastschutz (Black-Pro-Mist hält Schwarz knackig)
        let shadowAnchor = CIFilter(name: "CIToneCurve")
        shadowAnchor?.setValue(result, forKey: kCIInputImageKey)
        shadowAnchor?.setValue(CIVector(x: 0.0, y: 0.0), forKey: "inputPoint0")
        shadowAnchor?.setValue(CIVector(x: 0.14, y: max(0.0, 0.14 - 0.016 * norm)), forKey: "inputPoint1")
        shadowAnchor?.setValue(CIVector(x: 0.5, y: 0.5), forKey: "inputPoint2")
        shadowAnchor?.setValue(CIVector(x: 0.75, y: 0.75), forKey: "inputPoint3")
        shadowAnchor?.setValue(CIVector(x: 1.0, y: 1.0), forKey: "inputPoint4")
        if let anchored = shadowAnchor?.outputImage {
            result = anchored.cropped(to: extent)
        }

        return result
    }

    // MARK: - Organischer Dunkelkammer-Edge-Burn

    private static func applyEdgeBurn(to image: CIImage, strength: Double) -> CIImage {
        let norm = min(1.0, max(0.0, strength / 100.0))
        guard norm > 0 else { return image }
        let extent = image.extent

        let diagonal = hypot(extent.width, extent.height)
        guard diagonal > 0 else { return image }

        // Leicht asymmetrisches Zentrum + sanfter Abfall ab ~65 % der Diagonale
        let center = CGPoint(
            x: extent.midX - extent.width * 0.02,
            y: extent.midY + extent.height * 0.015
        )
        let edgeLuminance = CGFloat(1.0 - 0.52 * norm)

        let gradient = CIFilter.radialGradient()
        gradient.center = center
        gradient.radius0 = Float(diagonal * 0.325) // ~65 % Durchmesser bleiben hell
        gradient.radius1 = Float(diagonal * 0.58)
        gradient.color0 = CIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        gradient.color1 = CIColor(red: edgeLuminance, green: edgeLuminance, blue: edgeLuminance, alpha: 1.0)

        guard let rawMask = gradient.outputImage else { return image }

        // Leichte Ellipsen-Stauchung um das Zentrum für organische Dunkelkammer-Anmutung
        let toOrigin = CGAffineTransform(translationX: -center.x, y: -center.y)
        let stretch = CGAffineTransform(scaleX: 1.05, y: 0.96)
        let back = CGAffineTransform(translationX: center.x, y: center.y)
        let organicMask = rawMask
            .transformed(by: toOrigin.concatenating(stretch).concatenating(back))
            .cropped(to: extent)

        let multiply = CIFilter.multiplyBlendMode()
        multiply.inputImage = organicMask
        multiply.backgroundImage = image
        return (multiply.outputImage ?? image).cropped(to: extent)
    }

    // MARK: - Light Leak

    private static func applyLightLeak(to image: CIImage, strength: Double) -> CIImage {
        let norm = min(1.0, max(0.0, strength / 100.0))
        guard norm > 0 else { return image }
        let extent = image.extent

        let gradient = CIFilter.radialGradient()
        gradient.center = CGPoint(
            x: extent.minX + extent.width * 0.08,
            y: extent.maxY - extent.height * 0.08
        )
        gradient.radius0 = 0
        gradient.radius1 = Float(max(extent.width, extent.height) * 0.65)
        gradient.color0 = CIColor(red: 1.0, green: 0.44, blue: 0.10, alpha: CGFloat(norm * 0.55))
        gradient.color1 = CIColor(red: 0.92, green: 0.16, blue: 0.02, alpha: 0.0)

        guard let leak = gradient.outputImage?.cropped(to: extent) else { return image }

        let screen = CIFilter.screenBlendMode()
        screen.inputImage = leak
        screen.backgroundImage = image
        return (screen.outputImage ?? image).cropped(to: extent)
    }

    // MARK: - Tonwertabhängiges Mittelton-Korn

    private static let midtoneGrainFullResPixels: CGFloat = 1.6

    private static func applyMidtoneGrain(
        to image: CIImage,
        strength: Double,
        scale: CGFloat
    ) -> CIImage {
        let norm = min(1.0, max(0.0, strength / 100.0))
        guard norm > 0 else { return image }
        guard let noise = CIFilter.randomGenerator().outputImage else { return image }
        let extent = image.extent

        // 1. Rauschen entsättigen und um 0.5 zentrieren (0.5 ist neutral für Soft-Light)
        let desat = CIFilter.colorControls()
        desat.inputImage = noise
        desat.saturation = 0
        desat.brightness = 0
        desat.contrast = 1
        guard let grayNoise = desat.outputImage else { return image }

        let amp = CGFloat(0.26 * norm)
        let centerNoise = CIFilter.colorMatrix()
        centerNoise.inputImage = grayNoise
        centerNoise.rVector = CIVector(x: amp, y: 0, z: 0, w: 0)
        centerNoise.gVector = CIVector(x: 0, y: amp, z: 0, w: 0)
        centerNoise.bVector = CIVector(x: 0, y: 0, z: amp, w: 0)
        centerNoise.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        centerNoise.biasVector = CIVector(x: 0.5 * (1 - amp), y: 0.5 * (1 - amp), z: 0.5 * (1 - amp), w: 0)
        guard let centered = centerNoise.outputImage else { return image }

        let grainScale = max(0.05, scale * midtoneGrainFullResPixels)
        let scaledNoise = centered
            .transformed(by: CGAffineTransform(scaleX: grainScale, y: grainScale))
            .cropped(to: extent)

        // 2. Rec.709-Luminanz des Zielbildes berechnen und per Glockenkurve maskieren
        //    (0 bei Schwarz, 1 bei Mittelgrau, 0 bei Weiß)
        let luma = CIFilter.colorMatrix()
        luma.inputImage = image
        luma.rVector = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luma.gVector = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luma.bVector = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luma.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let lumaImg = luma.outputImage?.cropped(to: extent) else { return image }

        guard let maskCurve = CIFilter(name: "CIToneCurve") else { return image }
        maskCurve.setValue(lumaImg, forKey: kCIInputImageKey)
        maskCurve.setValue(CIVector(x: 0.0, y: 0.0), forKey: "inputPoint0")
        maskCurve.setValue(CIVector(x: 0.25, y: 0.6), forKey: "inputPoint1")
        maskCurve.setValue(CIVector(x: 0.5, y: 1.0), forKey: "inputPoint2")
        maskCurve.setValue(CIVector(x: 0.75, y: 0.6), forKey: "inputPoint3")
        maskCurve.setValue(CIVector(x: 1.0, y: 0.0), forKey: "inputPoint4")
        guard let maskImg = maskCurve.outputImage?.cropped(to: extent) else { return image }

        // 3. Korn über die Luminanzmaske gegen neutrales 0.5-Grau mischen
        let neutralGray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0))
            .cropped(to: extent)

        let blendMask = CIFilter.blendWithMask()
        blendMask.inputImage = scaledNoise
        blendMask.backgroundImage = neutralGray
        blendMask.maskImage = maskImg
        guard let maskedGrain = blendMask.outputImage?.cropped(to: extent) else { return image }

        // 4. Sanft per Soft-Light auf das Bild legen
        let softLight = CIFilter.softLightBlendMode()
        softLight.inputImage = maskedGrain
        softLight.backgroundImage = image
        return (softLight.outputImage ?? image).cropped(to: extent)
    }

    // MARK: - Helpers

    private static func scaleRGB(_ image: CIImage, factor: CGFloat) -> CIImage {
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        m.rVector = CIVector(x: factor, y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: factor, z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: factor, w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return m.outputImage ?? image
    }
}
