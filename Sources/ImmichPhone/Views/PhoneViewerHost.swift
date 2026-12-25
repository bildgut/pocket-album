import Nuke
import Observation
import SwiftUI
import UIKit

/// Animierte Flugdaten einer Kachel zwischen Rasterposition und Vollbild.
struct ViewerFlight: Equatable {
    static let animation = Animation.smooth(duration: 0.26)

    let assetId: String
    let image: UIImage?
    let from: CGRect
    let to: CGRect
    let isOpening: Bool
    var landed: Bool = false

    var currentFrame: CGRect {
        landed ? to : from
    }

    static func == (lhs: ViewerFlight, rhs: ViewerFlight) -> Bool {
        lhs.assetId == rhs.assetId
            && lhs.image === rhs.image
            && lhs.from == rhs.from
            && lhs.to == rhs.to
            && lhs.isOpening == rhs.isOpening
            && lhs.landed == rhs.landed
    }
}

/// Ergebnis der Rückflug-Entscheidung beim Schließen des Viewers.
enum PhoneViewerDismissTransition: Equatable {
    case flightToTile(assetId: String, targetFrame: CGRect)
    case fadeFallback(assetId: String)
}

/// Speichert sichtbare Kachel-Frames im Koordinatenraum des ``PhoneViewerHost``
/// unter der jeweiligen `assetId` (niemals `flachIndex`).
///
/// Bewusst **ohne** beobachtetes `frames`-Dictionary (`@ObservationIgnored`), damit
/// Geometrieänderungen beim Scrollen niemals SwiftUI-Redraws des gesamten Rasters
/// auslösen. Live-Anker (`UIView`) werden synchron erst bei Bedarf (Viewer-Flug,
/// Grid-Pinch, Date-Scroller) abgefragt.
@Observable @MainActor
final class PhoneViewerZoomSources {
    nonisolated static let coordinateSpaceName = "PhoneViewerHostSpace"

    private final class WeakAnchorBox {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    @ObservationIgnored private(set) var frames: [String: CGRect] = [:]
    @ObservationIgnored private var anchorViews: [String: WeakAnchorBox] = [:]
    @ObservationIgnored private var tokens: [String: UUID] = [:]

    /// Registriert eine UIKit-Ankeransicht unter `assetId` ohne laufende Scroll-Events.
    func registerAnchor(_ view: UIView, for assetId: String) {
        guard !assetId.isEmpty else { return }
        anchorViews[assetId] = WeakAnchorBox(view)
    }

    func unregisterAnchor(_ view: UIView, for assetId: String) {
        guard !assetId.isEmpty else { return }
        if anchorViews[assetId]?.view === view {
            anchorViews.removeValue(forKey: assetId)
        }
    }

    /// Registriert den Frame einer Kachel im Host-Koordinatenraum unter ihrer `assetId`.
    func register(assetId: String, frame: CGRect, token: UUID = UUID()) {
        guard !assetId.isEmpty, Self.isValidRect(frame) else {
            unregister(assetId: assetId, token: token)
            return
        }
        tokens[assetId] = token
        frames[assetId] = frame
    }

    /// Entfernt eine Kachel-Registrierung, sofern der Token zur letzten Registrierung passt
    /// (oder `token == nil` zum expliziten Löschen übergeben wurde).
    func unregister(assetId: String, token: UUID? = nil) {
        guard !assetId.isEmpty else { return }
        if let token, tokens[assetId] != token { return }
        tokens.removeValue(forKey: assetId)
        frames.removeValue(forKey: assetId)
    }

    /// Liefert den zuletzt gemeldeten Frame für `assetId`, falls vorhanden.
    func frame(for assetId: String) -> CGRect? {
        if let view = anchorViews[assetId]?.view, view.window != nil {
            let rect = view.convert(view.bounds, to: nil)
            if Self.isValidRect(rect) {
                return rect
            }
        }
        guard let rect = frames[assetId], Self.isValidRect(rect) else { return nil }
        return rect
    }

    /// Liefert den Frame für `assetId` nur dann, wenn die Kachel innerhalb von `containerBounds`
    /// sichtbar ist — sonst `nil` für den sanften Fade-Fallback.
    func visibleFrame(for assetId: String, in containerBounds: CGRect) -> CGRect? {
        guard let rect = frame(for: assetId),
              !containerBounds.isEmpty,
              containerBounds.width > 0,
              containerBounds.height > 0,
              rect.intersects(containerBounds) else {
            return nil
        }
        return rect
    }

    func isVisible(_ assetId: String, in containerBounds: CGRect) -> Bool {
        visibleFrame(for: assetId, in: containerBounds) != nil
    }

    /// Findet die sichtbare Kachel nahe `point` (oder in `containerBounds`), um beim Pinch-Wechsel
    /// der Spaltenzahl den Scroll-Anker am aktuellen Bild zu halten.
    func anchorAssetId(near point: CGPoint, in containerBounds: CGRect) -> (assetId: String, relativeY: CGFloat)? {
        guard !containerBounds.isEmpty, containerBounds.height > 0 else { return nil }
        var bestId: String?
        var bestFrame: CGRect = .zero
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (id, rect) in resolvedFrames() where rect.intersects(containerBounds) {
            let dx = rect.midX - point.x
            let dy = rect.midY - point.y
            let distance = dx * dx + dy * dy
            if distance < bestDistance {
                bestDistance = distance
                bestId = id
                bestFrame = rect
            }
        }
        guard let bestId else { return nil }
        let relativeY = min(max((bestFrame.midY - containerBounds.minY) / containerBounds.height, 0.05), 0.95)
        return (bestId, relativeY)
    }

    /// Findet die am weitesten oben sichtbare Kachel für die Positionierung der Datums-Pille.
    func topmostVisibleAssetId(in containerBounds: CGRect, topInset: CGFloat = 0) -> String? {
        let effectiveTop = containerBounds.minY + topInset
        var bestId: String?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for (id, rect) in resolvedFrames() where rect.intersects(containerBounds) {
            // Bevorzugt Kacheln, deren Oberkante auf oder knapp unterhalb von `effectiveTop` liegt.
            let yDelta = rect.maxY >= effectiveTop ? abs(rect.minY - effectiveTop) : (effectiveTop - rect.maxY) + 10_000
            let score = yDelta * 10_000 + rect.minX
            if score < bestScore {
                bestScore = score
                bestId = id
            }
        }
        return bestId
    }

    func clear() {
        tokens.removeAll()
        frames.removeAll()
        anchorViews.removeAll()
    }

    private func resolvedFrames() -> [(id: String, rect: CGRect)] {
        var result: [(id: String, rect: CGRect)] = []
        result.reserveCapacity(max(anchorViews.count, frames.count))
        var seenIds = Set<String>()
        seenIds.reserveCapacity(anchorViews.count)

        for (id, box) in anchorViews {
            guard let view = box.view, view.window != nil else { continue }
            let rect = view.convert(view.bounds, to: nil)
            if Self.isValidRect(rect) {
                seenIds.insert(id)
                result.append((id, rect))
            }
        }
        for (id, rect) in frames where !seenIds.contains(id) {
            if Self.isValidRect(rect) {
                result.append((id, rect))
            }
        }
        return result
    }

    private static func isValidRect(_ frame: CGRect) -> Bool {
        frame.width > 0
            && frame.height > 0
            && frame.minX.isFinite
            && frame.minY.isFinite
            && frame.width.isFinite
            && frame.height.isFinite
    }
}

/// ViewModifier, der einen leichten UIKit-Anker im Hintergrund einer Kachel unter
/// `assetId` registriert — ohne `.onGeometryChange`-Callback bei jedem Scroll-Frame.
struct PhoneViewerZoomAnchor: ViewModifier {
    let assetId: String
    var explicitSources: PhoneViewerZoomSources? = nil

    @Environment(PhoneViewerZoomSources.self) private var environmentSources: PhoneViewerZoomSources?

    private var activeSources: PhoneViewerZoomSources? {
        explicitSources ?? environmentSources
    }

    func body(content: Content) -> some View {
        content
            .background {
                PhoneViewerAnchorViewRepresentable(assetId: assetId, sources: activeSources)
            }
    }
}

private struct PhoneViewerAnchorViewRepresentable: UIViewRepresentable {
    let assetId: String
    let sources: PhoneViewerZoomSources?

    func makeUIView(context: Context) -> PhoneViewerAnchorUIView {
        let view = PhoneViewerAnchorUIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: PhoneViewerAnchorUIView, context: Context) {
        if let prevId = view.assetId, prevId != assetId {
            view.sources?.unregisterAnchor(view, for: prevId)
        } else if let prevSources = view.sources, prevSources !== sources, let prevId = view.assetId {
            prevSources.unregisterAnchor(view, for: prevId)
        }
        view.assetId = assetId
        view.sources = sources
        sources?.registerAnchor(view, for: assetId)
    }

    static func dismantleUIView(_ view: PhoneViewerAnchorUIView, coordinator: ()) {
        if let id = view.assetId {
            view.sources?.unregisterAnchor(view, for: id)
        }
        view.assetId = nil
        view.sources = nil
    }
}

private final class PhoneViewerAnchorUIView: UIView {
    var assetId: String?
    weak var sources: PhoneViewerZoomSources?
}

extension View {
    func phoneViewerZoomAnchor(assetId: String, sources: PhoneViewerZoomSources? = nil) -> some View {
        modifier(PhoneViewerZoomAnchor(assetId: assetId, explicitSources: sources))
    }
}

/// In-Place-Viewer-Host über der `TabView` in `PhoneRootView` — ersetzt `.fullScreenCover`
/// und animiert Kacheln ohne Hit-Testing-Blockade beim Schließen zurück ins Raster.
@Observable @MainActor
final class PhoneViewerHost {

    @Observable @MainActor
    final class Session: Identifiable {
        let id = UUID()
        var eintraege: [PhoneAlbumGridEintrag]
        let startIndex: Int
        var currentAssetId: String
        weak var zoomSources: PhoneViewerZoomSources?
        @ObservationIgnored let apiClient: ImmichAPIClient?
        @ObservationIgnored let pipeline: ImagePipeline?
        @ObservationIgnored let onGeloescht: (String) -> Void
        @ObservationIgnored let onFavoritGeaendert: (String, Bool) -> Void
        var isOpen = false
        var isClosing = false
        var flight: ViewerFlight?

        init(
            eintraege: [PhoneAlbumGridEintrag],
            startIndex: Int,
            currentAssetId: String,
            zoomSources: PhoneViewerZoomSources?,
            apiClient: ImmichAPIClient?,
            pipeline: ImagePipeline?,
            onGeloescht: @escaping (String) -> Void,
            onFavoritGeaendert: @escaping (String, Bool) -> Void
        ) {
            self.eintraege = eintraege
            self.startIndex = startIndex
            self.currentAssetId = currentAssetId
            self.zoomSources = zoomSources
            self.apiClient = apiClient
            self.pipeline = pipeline
            self.onGeloescht = onGeloescht
            self.onFavoritGeaendert = onFavoritGeaendert
        }

        var viewerContentOpacity: Double {
            if isClosing {
                return flight == nil ? (isOpen ? 1 : 0) : 0
            }
            if flight != nil {
                return 0
            }
            return isOpen ? 1 : 0
        }
    }

    private(set) var activeSession: Session?
    let zoomSources = PhoneViewerZoomSources()
    var hostBounds: CGRect = .zero
    private(set) var lastDismissTransition: PhoneViewerDismissTransition?
    @ObservationIgnored var imageLookup: (String, ImmichAPIClient?, ImagePipeline?) -> UIImage? = PhoneViewerHost.cachedImage

    /// Gibt Hit-Testing beim Schließen sofort frei (`false`), damit der Nutzer direkt
    /// weiter auf dem Raster tippen oder scrollen kann.
    var isHitTestingBlocked: Bool {
        activeSession.map { !$0.isClosing } ?? false
    }

    func updateHostBounds(_ bounds: CGRect) {
        guard !bounds.isEmpty else { return }
        hostBounds = bounds
    }

    func open(
        eintraege: [PhoneAlbumGridEintrag],
        startIndex: Int,
        zoomSources: PhoneViewerZoomSources? = nil,
        apiClient: ImmichAPIClient? = nil,
        pipeline: ImagePipeline? = nil,
        onGeloescht: @escaping (String) -> Void = { _ in },
        onFavoritGeaendert: @escaping (String, Bool) -> Void = { _, _ in }
    ) {
        guard eintraege.indices.contains(startIndex) else { return }
        let assetId = eintraege[startIndex].id
        let activeSources = zoomSources ?? self.zoomSources
        let session = Session(
            eintraege: eintraege,
            startIndex: startIndex,
            currentAssetId: assetId,
            zoomSources: activeSources,
            apiClient: apiClient,
            pipeline: pipeline,
            onGeloescht: onGeloescht,
            onFavoritGeaendert: onFavoritGeaendert
        )

        if !UIAccessibility.isReduceMotionEnabled,
           let tileFrame = activeSources.visibleFrame(for: assetId, in: hostBounds),
           let image = imageLookup(assetId, apiClient, pipeline) {
            let destination = Self.fittedFrame(imageSize: image.size, in: hostBounds)
            session.flight = ViewerFlight(
                assetId: assetId,
                image: image,
                from: tileFrame,
                to: destination,
                isOpening: true,
                landed: false
            )
        }

        lastDismissTransition = nil
        activeSession = session

        Task { @MainActor [weak self] in
            guard let self, self.activeSession?.id == session.id, !session.isClosing else { return }
            if UIAccessibility.isReduceMotionEnabled {
                session.flight = nil
                session.isOpen = true
            } else {
                withAnimation(ViewerFlight.animation) {
                    session.flight?.landed = true
                    session.isOpen = true
                } completion: {
                    Task { @MainActor in
                        guard self.activeSession?.id == session.id, !session.isClosing else { return }
                        session.flight = nil
                    }
                }
            }
        }
    }

    /// Aktualisiert die aktuell angezeigte Asset-ID nach Wischen im Viewer,
    /// sodass der Rückflug exakt zur richtigen Kachel zielt.
    func updateCurrentAsset(id: String) {
        guard let session = activeSession, !session.isClosing, !id.isEmpty else { return }
        session.currentAssetId = id
    }

    /// Löst das Schließen aus: Hit-Testing fällt sofort ab, Kachel fliegt bei Sichtbarkeit
    /// exakt zurück oder blendet per Fade-Fallback sanft aus, wenn sie offscreen liegt.
    func requestDismiss() {
        guard let session = activeSession, !session.isClosing else { return }
        // Sofortige Freigabe für das darunterliegende Raster.
        session.isClosing = true

        let targetId = session.currentAssetId
        let sources = session.zoomSources ?? self.zoomSources
        let transition = Self.resolveDismissTransition(for: targetId, zoomSources: sources, hostBounds: hostBounds)
        lastDismissTransition = transition

        switch transition {
        case .flightToTile(_, let tileFrame):
            if !UIAccessibility.isReduceMotionEnabled,
               let image = imageLookup(targetId, session.apiClient, session.pipeline) {
                let origin = Self.fittedFrame(imageSize: image.size, in: hostBounds)
                session.flight = ViewerFlight(
                    assetId: targetId,
                    image: image,
                    from: origin,
                    to: tileFrame,
                    isOpening: false,
                    landed: false
                )
            } else {
                session.flight = nil
            }
        case .fadeFallback:
            session.flight = nil
        }

        Task { @MainActor [weak self] in
            guard let self, self.activeSession?.id == session.id else { return }
            if UIAccessibility.isReduceMotionEnabled {
                session.flight = nil
                session.isOpen = false
                self.activeSession = nil
            } else {
                withAnimation(ViewerFlight.animation) {
                    session.flight?.landed = true
                    session.isOpen = false
                } completion: {
                    Task { @MainActor in
                        if self.activeSession?.id == session.id {
                            self.activeSession = nil
                        }
                    }
                }
            }
        }
    }

    func closeImmediately() {
        activeSession = nil
    }

    static func resolveDismissTransition(
        for assetId: String,
        zoomSources: PhoneViewerZoomSources,
        hostBounds: CGRect
    ) -> PhoneViewerDismissTransition {
        if let tileFrame = zoomSources.visibleFrame(for: assetId, in: hostBounds) {
            return .flightToTile(assetId: assetId, targetFrame: tileFrame)
        }
        return .fadeFallback(assetId: assetId)
    }

    static func fittedFrame(imageSize: CGSize?, in containerBounds: CGRect) -> CGRect {
        guard containerBounds.width > 0, containerBounds.height > 0 else { return .zero }
        guard let imageSize, imageSize.width > 0, imageSize.height > 0 else {
            return containerBounds
        }
        let ratio = imageSize.width / imageSize.height
        var fitted = CGSize(width: containerBounds.width, height: containerBounds.width / ratio)
        if fitted.height > containerBounds.height {
            fitted = CGSize(width: containerBounds.height * ratio, height: containerBounds.height)
        }
        return CGRect(
            x: containerBounds.minX + (containerBounds.width - fitted.width) / 2,
            y: containerBounds.minY + (containerBounds.height - fitted.height) / 2,
            width: fitted.width,
            height: fitted.height
        )
    }

    static func cachedImage(assetId: String, apiClient: ImmichAPIClient?, pipeline: ImagePipeline?) -> UIImage? {
        guard let apiClient, let pipeline else { return nil }
        for size in [ThumbnailSize.preview, .thumbnail] {
            let url = apiClient.thumbnailURL(assetId: assetId, size: size)
            let request = ImageRequest(url: url)
            if let cached = pipeline.cache[request] {
                return cached.image
            }
        }
        return nil
    }
}

extension View {
    func phoneViewerHost(_ host: PhoneViewerHost) -> some View {
        modifier(PhoneViewerHostModifier(host: host))
    }
}

private struct PhoneViewerHostModifier: ViewModifier {
    var host: PhoneViewerHost

    func body(content: Content) -> some View {
        ZStack {
            content
                .accessibilityHidden(host.activeSession != nil)
            PhoneViewerOverlay(host: host)
        }
        .coordinateSpace(.named(PhoneViewerZoomSources.coordinateSpaceName))
        .environment(host)
        .environment(host.zoomSources)
    }
}

private struct PhoneViewerOverlay: View {
    var host: PhoneViewerHost

    var body: some View {
        ZStack {
            GeometryReader { proxy in
                let bounds = proxy.frame(in: .named(PhoneViewerZoomSources.coordinateSpaceName))
                ZStack {
                    Color.clear
                    // Nur während der Ein-/Ausflug-Animation aktiv: danach steuert
                    // `PhoneAssetView` selbst `backdropAlpha`, damit Drag-Down und
                    // Pinch-Out das Raster darunter wieder sichtbar machen.
                    if let session = host.activeSession, session.flight != nil {
                        Color.black
                            .opacity(session.isOpen ? 1 : 0)
                    }
                }
                .onAppear { host.updateHostBounds(bounds) }
                .onChange(of: bounds) { _, newBounds in
                    host.updateHostBounds(newBounds)
                }
            }
            .ignoresSafeArea()

            // `PhoneAssetView` bleibt in der regulären Safe Area, damit Aktionsleiste
            // und LIVE-Badge sauber unter Statusleiste / Dynamic Island sitzen.
            if let session = host.activeSession {
                viewerContent(for: session)
                    .accessibilityAddTraits(session.isOpen ? .isModal : [])
            }

            if let session = host.activeSession,
               let flight = session.flight,
               let image = flight.image {
                GeometryReader { _ in
                    let origin = host.hostBounds.origin
                    let frame = flight.currentFrame.offsetBy(dx: -origin.x, dy: -origin.y)
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: frame.width, height: frame.height)
                        .clipped()
                        .position(x: frame.midX, y: frame.midY)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(host.isHitTestingBlocked)
    }

    @ViewBuilder
    private func viewerContent(for session: PhoneViewerHost.Session) -> some View {
        PhoneAssetView(
            eintraege: session.eintraege,
            start: session.startIndex,
            onGeloescht: { id in
                session.eintraege.removeAll { $0.id == id }
                session.onGeloescht(id)
            },
            onFavoritGeaendert: { id, ist in
                if let idx = session.eintraege.firstIndex(where: { $0.id == id }) {
                    session.eintraege[idx] = session.eintraege[idx].mitFavorit(ist)
                }
                session.onFavoritGeaendert(id, ist)
            },
            onRequestDismiss: {
                host.requestDismiss()
            },
            onCurrentAssetChanged: { id in
                host.updateCurrentAsset(id: id)
            }
        )
        .id(session.id)
        .opacity(session.viewerContentOpacity)
    }
}
