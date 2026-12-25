import Foundation
import CoreGraphics
import ImageIO

/// Haptische Papier-, Leinen- und Analogfilm-Texturen für das gemeinsame Collage-Rendering.
/// Läuft plattformneutral über CoreGraphics/ImageIO (ohne UIKit/AppKit-Import).
enum BentoSurfaceTexture: String, CaseIterable, Sendable {
    case cottonPaper = "collage_tex_cotton_paper"
    case warmLinen = "collage_tex_warm_linen"
    case filmDust = "collage_tex_film_dust"
    case lightLeak = "collage_tex_light_leak"
}

enum BentoTextureLibrary {
    private final class BundleAnchor {}

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: [String: CGImage] = [:]
    private nonisolated(unsafe) static var missingKeys: Set<String> = []

    /// Leert den In-Memory-Textur-Cache (z. B. bei iOS Memory Warnings).
    static func clearCache() {
        lock.lock()
        cache.removeAll()
        missingKeys.removeAll()
        lock.unlock()
    }

    /// Lädt (und cacht) die Textur aus dem App-/Extension-Bundle.
    static func image(for texture: BentoSurfaceTexture, bundle: Bundle = .main) -> CGImage? {
        let cacheKey = "\(bundle.bundleIdentifier ?? "main"):\(texture.rawValue)"

        lock.lock()
        if let cached = cache[cacheKey] {
            lock.unlock()
            return cached
        }
        if missingKeys.contains(cacheKey) {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let url = findResourceURL(named: texture.rawValue, preferredBundle: bundle)
        guard let url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            lock.lock()
            missingKeys.insert(cacheKey)
            lock.unlock()
            return nil
        }

        lock.lock()
        cache[cacheKey] = cgImage
        lock.unlock()
        return cgImage
    }

    /// Zeichnet die Textur proportional (Aspect-Fill) in einen Top-Left-CGContext.
    static func drawTexture(
        _ texture: BentoSurfaceTexture,
        in ctx: CGContext,
        rect: CGRect,
        blendMode: CGBlendMode,
        alpha: CGFloat,
        bundle: Bundle = .main
    ) {
        guard rect.width > 1, rect.height > 1, alpha > 0.001 else { return }
        guard let cgImage = image(for: texture, bundle: bundle) else { return }

        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        guard imgW > 0, imgH > 0 else { return }

        // Proportionaler Aspect-Fill in lokalem (0,0)-Koordinatensystem, damit
        // rechteckige Canvases die Papier- oder Leinenfaser nicht verzerren.
        let scale = max(rect.width / imgW, rect.height / imgH)
        let drawW = imgW * scale
        let drawH = imgH * scale
        let drawRect = CGRect(
            x: (rect.width - drawW) * 0.5,
            y: (rect.height - drawH) * 0.5,
            width: drawW,
            height: drawH
        )

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: rect)
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.setBlendMode(blendMode)
        ctx.setAlpha(alpha)
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: drawRect)
    }

    /// Wendet das zum Bento-Theme passende subtile Oberflächen-Finish auf den Hintergrund an.
    static func drawThemeBackdropTexture(
        for theme: BentoCollageTheme,
        in ctx: CGContext,
        rect: CGRect,
        bundle: Bundle = .main
    ) {
        switch theme {
        case .editorial, .postcard, .adaptive:
            drawTexture(.cottonPaper, in: ctx, rect: rect, blendMode: .multiply, alpha: 0.18, bundle: bundle)
        case .terracotta, .sage, .brutalist:
            drawTexture(.warmLinen, in: ctx, rect: rect, blendMode: .multiply, alpha: 0.16, bundle: bundle)
        case .retroPrint:
            drawTexture(.filmDust, in: ctx, rect: rect, blendMode: .screen, alpha: 0.18, bundle: bundle)
        case .cinema, .navy, .adaptiveDark:
            drawTexture(.filmDust, in: ctx, rect: rect, blendMode: .screen, alpha: 0.10, bundle: bundle)
        case .clean:
            break
        }
    }

    private static func findResourceURL(named name: String, preferredBundle: Bundle) -> URL? {
        let candidates = [preferredBundle, Bundle(for: BundleAnchor.self)] + Bundle.allBundles
        for candidate in candidates {
            if let direct = candidate.url(forResource: name, withExtension: "jpg") {
                return direct
            }
            if let nested = candidate.url(forResource: name, withExtension: "jpg", subdirectory: "CollageTextures") {
                return nested
            }
        }
        return nil
    }
}
