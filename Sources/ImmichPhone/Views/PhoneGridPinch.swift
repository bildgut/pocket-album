import Observation
import QuartzCore
import SwiftUI

/// Zustand und Apple-Photos-Übergangslogik für dynamisches Spalten-Kneifen im Fotoraster
/// auf Basis von Wave-1 ``GridZoomTransition`` und ``GridZoomSettle``.
@Observable @MainActor
final class PhoneGridPinchModel {

    private(set) var columns: Int
    let isPad: Bool
    private(set) var transition: GridZoomTransition?
    private(set) var activeSettle: GridZoomSettle?
    private(set) var gridWidth: CGFloat = 393
    private(set) var gridHeight: CGFloat = 852
    private(set) var pinchAnchor: UnitPoint = .center
    private(set) var boundaryScale: CGFloat = 1

    private var isPinching = false
    private var baseScale: CGFloat = 1
    private var targetColumns: Int?
    @ObservationIgnored private var samples: [(time: TimeInterval, scale: CGFloat)] = []
    @ObservationIgnored nonisolated(unsafe) private var displayLink: CADisplayLink?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> TimeInterval
    @ObservationIgnored private let usesDisplayLink: Bool
    @ObservationIgnored var onColumnsCommitted: ((Int, CGPoint) -> Void)?

    deinit {
        displayLink?.invalidate()
    }

    var isActive: Bool {
        isPinching || activeSettle != nil
    }

    var visualScale: CGFloat {
        transition?.scale ?? boundaryScale
    }

    var displayColumns: Int {
        PhoneRasterSpalten.effectiveColumns(
            baseColumns: columns,
            viewportWidth: gridWidth,
            viewportHeight: gridHeight,
            isPad: isPad
        )
    }

    init(
        isPad: Bool? = nil,
        defaults: UserDefaults = AppEnvironment.defaults,
        usesDisplayLink: Bool = true,
        now: @escaping () -> TimeInterval = { CACurrentMediaTime() }
    ) {
        let resolvedIsPad = isPad ?? PhoneRasterSpalten.isPadDevice
        self.isPad = resolvedIsPad
        self.defaults = defaults
        self.usesDisplayLink = usesDisplayLink
        self.now = now
        self.columns = PhoneRasterSpalten.savedColumns(isPad: resolvedIsPad, defaults: defaults)
    }

    @ObservationIgnored private var lastPinchLocation: CGPoint = .zero

    func updateViewport(width: CGFloat, height: CGFloat) {
        if width > 0 { gridWidth = width }
        if height > 0 { gridHeight = height }
    }

    func syncFromStorage() {
        guard !isActive else { return }
        let stored = PhoneRasterSpalten.savedColumns(isPad: isPad, defaults: defaults)
        if columns != stored {
            columns = stored
        }
    }

    func handlePinchChanged(scale: CGFloat, location: CGPoint, time: TimeInterval? = nil) {
        guard scale.isFinite, scale > 0 else { return }
        let currentTime = time ?? now()
        lastPinchLocation = location

        if !isPinching {
            if let currentTransition = transition, activeSettle != nil {
                stopSettling()
                baseScale = 1 / max(0.01, currentTransition.scale)
            } else {
                baseScale = 1
                targetColumns = nil
                samples.removeAll()
            }
            isPinching = true
            if gridWidth > 0, gridHeight > 0 {
                pinchAnchor = UnitPoint(
                    x: min(max(location.x / gridWidth, 0), 1),
                    y: min(max(location.y / gridHeight, 0), 1)
                )
            }
        }

        samples.append((currentTime, scale))
        samples.removeAll { currentTime - $0.time > 0.12 }

        follow(scale: scale / max(0.01, baseScale), location: location)
    }

    func handlePinchEnded(cancelled: Bool = false, velocity: CGFloat? = nil, time: TimeInterval? = nil) {
        guard isPinching else { return }
        isPinching = false

        guard let currentTransition = transition else {
            withAnimation(.smooth(duration: 0.22)) {
                boundaryScale = 1
            }
            baseScale = 1
            targetColumns = nil
            return
        }

        let currentTime = time ?? now()
        let rawVelocity = velocity ?? measuredScaleVelocity
        let effectiveVelocity = rawVelocity / max(0.01, baseScale)
        let settle = GridZoomSettle.letGo(
            progress: currentTransition.progress,
            scaleVelocity: effectiveVelocity,
            ratio: currentTransition.ratio,
            cancelled: cancelled,
            at: currentTime
        )
        startSettling(settle)
    }

    @discardableResult
    func stepSettle(at time: TimeInterval) -> Bool {
        guard let settle = activeSettle,
              var currentTransition = transition else {
            stopSettling()
            return true
        }
        let evaluated = settle.progress(at: time)
        if evaluated.done {
            stopSettling()
            if settle.to == 1, let target = targetColumns {
                arrive(at: target)
            } else {
                goBack()
            }
            baseScale = 1
            return true
        }
        currentTransition.progress = evaluated.progress
        transition = currentTransition
        return false
    }

    /// Direktes Setzen einer Spaltenzahl (z. B. programmatisch oder in Tests), immer geklemmt und persistiert.
    @discardableResult
    func setColumns(_ newColumns: Int) -> Int {
        let clamped = PhoneRasterSpalten.saveColumns(newColumns, isPad: isPad, defaults: defaults)
        columns = clamped
        return clamped
    }

    // MARK: - Intern

    private var measuredScaleVelocity: CGFloat {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let dt = last.time - first.time
        guard dt > 0.008 else { return 0 }
        return (last.scale - first.scale) / CGFloat(dt)
    }

    private func follow(scale effectiveScale: CGFloat, location: CGPoint) {
        let step = effectiveScale < 1 ? 1 : -1
        let next = columns + step
        let range = PhoneRasterSpalten.columnsRange(isPad: isPad)

        guard abs(effectiveScale - 1) > 0.001, range.contains(next) else {
            transition = nil
            targetColumns = nil
            if !range.contains(next) {
                let delta = effectiveScale - 1
                let damped = delta >= 0
                    ? min(GridZoomSettle.giveBeyond, delta * 0.15)
                    : -min(GridZoomSettle.giveBeyond, (-delta) * 0.15)
                boundaryScale = 1 + damped
            } else {
                boundaryScale = 1
            }
            return
        }

        boundaryScale = 1
        let fromPitch = PhoneRasterSpalten.rowPitch(width: gridWidth, columns: columns)
        let toPitch = PhoneRasterSpalten.rowPitch(width: gridWidth, columns: next)

        if targetColumns != next || transition == nil {
            targetColumns = next
            transition = GridZoomTransition(
                fromLevel: columns,
                toLevel: next,
                fromPitch: fromPitch,
                toPitch: toPitch,
                fromOffset: 0,
                toOffset: 0,
                fromAnchor: location,
                toAnchor: location,
                progress: 0
            )
        }

        guard let ratio = transition?.ratio, abs(ratio - 1) > 0.0001 else { return }
        let progress = (effectiveScale - 1) / (ratio - 1)
        if progress >= 1, range.contains(next + step) {
            arrive(at: next)
            baseScale *= ratio
            follow(scale: effectiveScale / ratio, location: location)
            return
        }

        transition?.progress = GridZoomSettle.given(max(0, progress))
    }

    private func arrive(at newColumns: Int) {
        let committed = PhoneRasterSpalten.saveColumns(newColumns, isPad: isPad, defaults: defaults)
        transition = nil
        targetColumns = nil
        boundaryScale = 1
        withAnimation(.smooth(duration: 0.22)) {
            columns = committed
        }
        onColumnsCommitted?(committed, lastPinchLocation)
    }

    private func goBack() {
        transition = nil
        targetColumns = nil
        boundaryScale = 1
    }

    private func startSettling(_ settle: GridZoomSettle) {
        activeSettle = settle
        guard usesDisplayLink else { return }
        stopDisplayLinkOnly()
        let proxy = DisplayLinkTarget { [weak self] link in
            MainActor.assumeIsolated {
                _ = self?.stepSettle(at: link.targetTimestamp)
            }
        }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLinkOnly() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func stopSettling() {
        stopDisplayLinkOnly()
        activeSettle = nil
    }
}

private final class DisplayLinkTarget: NSObject {
    private let handler: (CADisplayLink) -> Void

    init(_ handler: @escaping (CADisplayLink) -> Void) {
        self.handler = handler
    }

    @objc func tick(_ link: CADisplayLink) {
        handler(link)
    }
}

/// ViewModifier für Apple-Photos-Pinch auf einem `ScrollView`-Fotoraster.
struct PhoneGridPinchModifier: ViewModifier {
    var model: PhoneGridPinchModel
    var scrollProxy: ScrollViewProxy? = nil
    var explicitZoomSources: PhoneViewerZoomSources? = nil
    @Environment(PhoneViewerZoomSources.self) private var environmentZoomSources: PhoneViewerZoomSources?
    @Environment(PhoneViewerHost.self) private var viewerHost: PhoneViewerHost?
    @AppStorage(PhoneRasterSpalten.columnsStorageKey, store: AppEnvironment.defaults)
    private var storedColumns: Int = 0
    @State private var hostViewportFrame: CGRect = .zero

    private var activeZoomSources: PhoneViewerZoomSources? {
        explicitZoomSources ?? environmentZoomSources
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(model.visualScale, anchor: model.pinchAnchor)
            .clipped()
            .scrollDisabled(model.isActive)
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        model.handlePinchChanged(
                            scale: value.magnification,
                            location: value.startLocation,
                            time: value.time.timeIntervalSinceReferenceDate
                        )
                    }
                    .onEnded { value in
                        model.handlePinchEnded(
                            cancelled: false,
                            velocity: value.velocity,
                            time: value.time.timeIntervalSinceReferenceDate
                        )
                    }
            )
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(PhoneViewerZoomSources.coordinateSpaceName))
            } action: { frame in
                hostViewportFrame = frame
                model.updateViewport(width: frame.width, height: frame.height)
            }
            .onAppear {
                model.syncFromStorage()
                wireAnchorRestoration()
            }
            .onChange(of: storedColumns) {
                model.syncFromStorage()
            }
            .sensoryFeedback(.selection, trigger: model.columns)
    }

    private func wireAnchorRestoration() {
        model.onColumnsCommitted = { [weak model] _, pinchPoint in
            guard let model, let scrollProxy, let zoomSources = activeZoomSources else { return }
            let bounds: CGRect
            if !hostViewportFrame.isEmpty {
                bounds = hostViewportFrame
            } else {
                bounds = viewerHost?.hostBounds ?? CGRect(x: 0, y: 0, width: model.gridWidth, height: model.gridHeight)
            }
            let targetPoint = CGPoint(
                x: bounds.minX + pinchPoint.x,
                y: bounds.minY + pinchPoint.y
            )
            guard let anchor = zoomSources.anchorAssetId(near: targetPoint, in: bounds) else { return }
            Task { @MainActor in
                await Task.yield()
                withAnimation(.smooth(duration: 0.22)) {
                    scrollProxy.scrollTo(anchor.assetId, anchor: UnitPoint(x: 0.5, y: anchor.relativeY))
                }
            }
        }
    }
}

extension View {
    func phoneGridPinch(
        _ model: PhoneGridPinchModel,
        scrollProxy: ScrollViewProxy? = nil,
        zoomSources: PhoneViewerZoomSources? = nil
    ) -> some View {
        modifier(PhoneGridPinchModifier(model: model, scrollProxy: scrollProxy, explicitZoomSources: zoomSources))
    }
}
