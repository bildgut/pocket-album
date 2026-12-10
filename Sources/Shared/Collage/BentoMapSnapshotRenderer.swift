import Foundation
import CoreGraphics
#if canImport(MapKit)
import MapKit
#endif

/// Rendert eine minimalistische, theme-abgestimmte Reisekarte aus den GPS-Koordinaten
/// der gewählten Fotos (`MKMapSnapshotter` + gestrichelte Route & Akzent-Pins).
enum BentoMapSnapshotRenderer {

    struct MapCoordinate: Equatable, Hashable, Sendable {
        let latitude: Double
        let longitude: Double
    }

    static func coordinates(from photos: [BentoPhotoInput]) -> [MapCoordinate] {
        var result: [MapCoordinate] = []
        for photo in photos where photo.hasCoordinate {
            guard let lat = photo.latitude, let lon = photo.longitude else { continue }
            let coord = MapCoordinate(latitude: lat, longitude: lon)
            // Nahezu identische Punkte zusammenfassen (ca. < 150 m)
            let isDuplicate = result.contains {
                abs($0.latitude - lat) < 0.0015 && abs($0.longitude - lon) < 0.0015
            }
            if !isDuplicate {
                result.append(coord)
            }
        }
        return result
    }

    static func renderMapSnapshot(
        coordinates: [MapCoordinate],
        size: CGSize,
        isDark: Bool,
        accent: BentoRGB
    ) async -> CGImage? {
        guard !coordinates.isEmpty, size.width >= 40, size.height >= 40 else { return nil }

        #if canImport(MapKit)
        let options = MKMapSnapshotter.Options()
        options.size = CGSize(width: min(900, max(160, size.width)), height: min(900, max(160, size.height)))
        options.mapType = .mutedStandard
        options.showsBuildings = false
        options.pointOfInterestFilter = .excludingAll
        options.region = region(for: coordinates)

        #if os(macOS)
        // `NSAppearance` vermeiden (AppKit-Verbot in Sources/Shared); MapKit übernimmt Standard-Darstellung.
        #else
        options.traitCollection = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        #endif

        let snapshotter = MKMapSnapshotter(options: options)
        do {
            let snapshot = try await snapshotter.start()
            return drawPinsAndRoute(on: snapshot, coordinates: coordinates, accent: accent)
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }

    #if canImport(MapKit)
    private static func region(for coordinates: [MapCoordinate]) -> MKCoordinateRegion {
        let lats = coordinates.map(\.latitude)
        let lons = coordinates.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else {
            return MKCoordinateRegion()
        }
        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2.0,
            longitude: (minLon + maxLon) / 2.0
        )
        let latDelta = max(0.035, (maxLat - minLat) * 1.65)
        let lonDelta = max(0.045, (maxLon - minLon) * 1.65)
        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: min(120, latDelta), longitudeDelta: min(160, lonDelta))
        )
    }

    private static func drawPinsAndRoute(
        on snapshot: MKMapSnapshotter.Snapshot,
        coordinates: [MapCoordinate],
        accent: BentoRGB
    ) -> CGImage? {
        #if os(macOS)
        guard let baseCG = snapshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        #else
        guard let baseCG = snapshot.image.cgImage else {
            return nil
        }
        #endif

        let width = baseCG.width
        let height = baseCG.height
        guard width > 0, height > 0 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return baseCG
        }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.draw(baseCG, in: rect)

        // Top-Left-Koordinatensystem für `snapshot.point(for:)`
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        let scaleX = CGFloat(width) / max(1, snapshot.image.size.width)
        let scaleY = CGFloat(height) / max(1, snapshot.image.size.height)

        let points: [CGPoint] = coordinates.map { coord in
            let p = snapshot.point(for: CLLocationCoordinate2D(latitude: coord.latitude, longitude: coord.longitude))
            return CGPoint(x: p.x * scaleX, y: p.y * scaleY)
        }

        let accentCG = CGColor(colorSpace: colorSpace, components: [accent.r, accent.g, accent.b, 0.95])!
        let haloCG = CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.92])!

        if points.count >= 2 {
            ctx.saveGState()
            ctx.setStrokeColor(accentCG)
            ctx.setLineWidth(max(2.0, CGFloat(min(width, height)) * 0.008))
            ctx.setLineDash(phase: 0, lengths: [8, 6])
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: points[0])
            for pt in points.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        let pinRadius = max(6.0, CGFloat(min(width, height)) * 0.024)
        for (idx, pt) in points.enumerated() {
            let r = idx == 0 ? pinRadius * 1.2 : pinRadius
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: 2),
                blur: 5,
                color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.35])!
            )
            ctx.setFillColor(haloCG)
            ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            ctx.restoreGState()

            let innerR = r * 0.68
            ctx.setFillColor(accentCG)
            ctx.fillEllipse(in: CGRect(x: pt.x - innerR, y: pt.y - innerR, width: innerR * 2, height: innerR * 2))
        }

        return ctx.makeImage()
    }
    #endif
}
