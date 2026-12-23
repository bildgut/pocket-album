import AVFoundation
import SwiftUI
import UIKit

/// Reine Geometrie- und Gestenlogik für den zoombaren Foto-/Video-Viewer.
enum PhoneViewerZoomMath {
    static func shouldBeginDismissPan(velocity: CGPoint, isZoomed: Bool, isScrubbing: Bool) -> Bool {
        guard !isZoomed, !isScrubbing else { return false }
        return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.5
    }

    static func fittedSize(aspectRatio: CGFloat, in bounds: CGSize) -> CGSize {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let ratio = max(0.01, aspectRatio)
        var fitted = CGSize(width: bounds.width, height: bounds.width / ratio)
        if fitted.height > bounds.height {
            fitted = CGSize(width: bounds.height * ratio, height: bounds.height)
        }
        return fitted
    }

    static func doubleTapZoomRect(
        tapPoint: CGPoint,
        fittedSize: CGSize,
        viewportSize: CGSize,
        maxZoom: CGFloat
    ) -> CGRect {
        guard fittedSize.width > 0, fittedSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return .zero
        }
        let fill = max(viewportSize.width / fittedSize.width, viewportSize.height / fittedSize.height)
        let scale = min(maxZoom, max(2.0, min(4.0, fill)))
        let rectW = viewportSize.width / scale
        let rectH = viewportSize.height / scale
        let rawX = tapPoint.x - rectW / 2
        let rawY = tapPoint.y - rectH / 2
        let maxX = max(0, fittedSize.width - rectW)
        let maxY = max(0, fittedSize.height - rectH)
        let clampedX = rectW >= fittedSize.width
            ? (fittedSize.width - rectW) / 2
            : min(max(0, rawX), maxX)
        let clampedY = rectH >= fittedSize.height
            ? (fittedSize.height - rectH) / 2
            : min(max(0, rawY), maxY)
        return CGRect(x: clampedX, y: clampedY, width: rectW, height: rectH)
    }
}

/// Gemeinsame Pager-Unterbrechung: bricht beim Pull-Down-Start einen eventuell
/// angelaufenen Seitenwisch des übergeordneten `TabView`-ScrollViews ab,
/// ohne `isScrollEnabled` anzufassen.
enum PhoneViewerPagingHelper {
    @MainActor
    static func cancelAncestorPagingPan(from view: UIView, excluding ownScrollView: UIScrollView? = nil) {
        var ancestor = view.superview
        while let current = ancestor {
            if let pagingScrollView = current as? UIScrollView,
               pagingScrollView !== ownScrollView {
                pagingScrollView.panGestureRecognizer.isEnabled = false
                pagingScrollView.panGestureRecognizer.isEnabled = true
                return
            }
            ancestor = current.superview
        }
    }
}

/// Zoom- und schwenkbare Fotoansicht auf Basis eines nativen `UIScrollView`
/// (Pinch-to-Zoom um den Fingerschwerpunkt 1…8×, trägheitsgeführtes Panning,
/// Doppeltipp-Zoom am Tipp-Punkt, Pinch-Out `< 0,8×` zum Schließen, Live-Photo-Hold
/// sowie Pull-Down-Dismiss über UIKit `UIPanGestureRecognizer`).
struct PhoneZoombareFotoflaeche: UIViewRepresentable {
    let assetId: String
    let image: UIImage?
    let isCurrentPage: Bool
    var prefersHDR: Bool = true
    let liveController: PhoneLivePhotoController
    var onSingleTap: () -> Void = {}
    var onZoomChanged: (Bool) -> Void = { _ in }
    var onPinchCloseChanged: (CGFloat?) -> Void = { _ in }
    var onPinchCloseEnded: (CGFloat) -> Bool = { _ in false }
    var onDismissDragChanged: (CGSize) -> Void = { _ in }
    var onDismissDragEnded: (CGSize, CGSize) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> PhoneZoomFotoContainerView {
        let view = PhoneZoomFotoContainerView()
        view.coordinator = context.coordinator
        view.configure(
            assetId: assetId,
            image: image,
            isCurrentPage: isCurrentPage,
            prefersHDR: prefersHDR,
            liveController: liveController
        )
        return view
    }

    func updateUIView(_ view: PhoneZoomFotoContainerView, context: Context) {
        context.coordinator.parent = self
        view.configure(
            assetId: assetId,
            image: image,
            isCurrentPage: isCurrentPage,
            prefersHDR: prefersHDR,
            liveController: liveController
        )
    }

    static func dismantleUIView(_ view: PhoneZoomFotoContainerView, coordinator: Coordinator) {
        view.detachLiveLayer()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: PhoneZoombareFotoflaeche
        weak var containerView: PhoneZoomFotoContainerView?
        private var lastZoomedIn = false

        init(parent: PhoneZoombareFotoflaeche) {
            self.parent = parent
        }

        func resetZoomReporting() {
            if lastZoomedIn {
                lastZoomedIn = false
                parent.onZoomChanged(false)
            }
        }

        // MARK: UIScrollViewDelegate

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            containerView?.pictureView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            containerView?.centrePicture()
            let zoomed = scrollView.zoomScale > 1.01
            scrollView.alwaysBounceHorizontal = zoomed
            scrollView.alwaysBounceVertical = zoomed
            if zoomed != lastZoomedIn {
                lastZoomedIn = zoomed
                parent.onZoomChanged(zoomed)
            }
            if scrollView.zoomScale < 0.99, scrollView.isZooming {
                parent.onPinchCloseChanged(scrollView.zoomScale)
            } else if !scrollView.isZooming && scrollView.zoomScale >= 0.99 {
                parent.onPinchCloseChanged(nil)
            }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            guard scale < 0.99 else {
                parent.onPinchCloseChanged(nil)
                return
            }
            if !parent.onPinchCloseEnded(scale) {
                parent.onPinchCloseChanged(nil)
                scrollView.setZoomScale(1, animated: true)
            }
        }

        // MARK: UIKit-Gesten

        @objc func handleSingleTap() {
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = containerView?.scrollView,
                  let pictureView = containerView?.pictureView else { return }
            if scrollView.zoomScale > 1.01 {
                scrollView.setZoomScale(1, animated: true)
                return
            }
            let rect = PhoneViewerZoomMath.doubleTapZoomRect(
                tapPoint: recognizer.location(in: pictureView),
                fittedSize: pictureView.bounds.size,
                viewportSize: scrollView.bounds.size,
                maxZoom: scrollView.maximumZoomScale
            )
            guard !rect.isEmpty else { return }
            scrollView.zoom(to: rect, animated: true)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard parent.liveController.isLivePhoto else { return }
            switch recognizer.state {
            case .began:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.liveController.playWhole()
            case .ended, .cancelled, .failed:
                parent.liveController.stopWhole()
            default:
                break
            }
        }

        @objc func handleDismissPan(_ recognizer: UIPanGestureRecognizer) {
            guard let containerView else { return }
            let translation = recognizer.translation(in: containerView)
            let moved = CGSize(width: translation.x, height: translation.y)
            switch recognizer.state {
            case .began:
                PhoneViewerPagingHelper.cancelAncestorPagingPan(
                    from: containerView,
                    excluding: containerView.scrollView
                )
                parent.onDismissDragChanged(moved)
            case .changed:
                parent.onDismissDragChanged(moved)
            case .ended:
                let vel = recognizer.velocity(in: containerView)
                parent.onDismissDragEnded(moved, CGSize(width: vel.x, height: vel.y))
            case .cancelled, .failed:
                parent.onDismissDragEnded(.zero, .zero)
            default:
                break
            }
        }

        // MARK: UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let containerView else { return true }
            let isZoomed = containerView.scrollView.zoomScale > 1.01
            if gestureRecognizer === containerView.longPressGesture {
                return parent.liveController.isLivePhoto && !isZoomed
            }
            if gestureRecognizer === containerView.dismissPanGesture,
               let pan = gestureRecognizer as? UIPanGestureRecognizer {
                let velocity = pan.velocity(in: containerView)
                return PhoneViewerZoomMath.shouldBeginDismissPan(
                    velocity: velocity,
                    isZoomed: isZoomed,
                    isScrubbing: false
                )
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

final class PhoneZoomFotoContainerView: UIView {
    static let maximumZoom: CGFloat = 8

    let scrollView = UIScrollView()
    let pictureView = UIImageView()

    private(set) var singleTapGesture: UITapGestureRecognizer?
    private(set) var doubleTapGesture: UITapGestureRecognizer?
    private(set) var longPressGesture: UILongPressGestureRecognizer?
    private(set) var dismissPanGesture: UIPanGestureRecognizer?

    weak var coordinator: PhoneZoombareFotoflaeche.Coordinator? {
        didSet {
            coordinator?.containerView = self
            scrollView.delegate = coordinator
        }
    }

    private var currentAssetId: String?
    private var wasCurrentPage = false
    private weak var attachedLiveLayer: AVPlayerLayer?
    private var aspectRatio: CGFloat = 1
    private var hasKnownAspectRatio = false
    private var fittedFor: (bounds: CGSize, aspectRatio: CGFloat)?
    private var gesturesInstalled = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.minimumZoomScale = 0.5
        scrollView.maximumZoomScale = Self.maximumZoom
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        scrollView.bouncesZoom = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.backgroundColor = .clear
        addSubview(scrollView)

        pictureView.contentMode = .scaleAspectFit
        pictureView.clipsToBounds = true
        pictureView.preferredImageDynamicRange = .high
        pictureView.isAccessibilityElement = true
        pictureView.accessibilityTraits = .image
        scrollView.addSubview(pictureView)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        assetId: String,
        image: UIImage?,
        isCurrentPage: Bool,
        prefersHDR: Bool = true,
        liveController: PhoneLivePhotoController
    ) {
        installGesturesIfNeeded()

        let targetRange: UIImage.DynamicRange = prefersHDR ? .high : .standard
        if pictureView.preferredImageDynamicRange != targetRange {
            pictureView.preferredImageDynamicRange = targetRange
        }

        let assetChanged = currentAssetId != assetId
        if assetChanged {
            currentAssetId = assetId
            hasKnownAspectRatio = false
            aspectRatio = 1
            fittedFor = nil
            resetZoom()
        } else if wasCurrentPage && !isCurrentPage {
            resetZoom()
        }
        wasCurrentPage = isCurrentPage

        if pictureView.image !== image {
            pictureView.image = image
            if let image, image.size.height > 0 {
                let newRatio = max(0.01, image.size.width / image.size.height)
                let needsRefit = !hasKnownAspectRatio || abs(newRatio - aspectRatio) > 0.01
                hasKnownAspectRatio = true
                aspectRatio = newRatio
                if needsRefit && scrollView.zoomScale <= 1.01 {
                    fitPicture()
                }
            }
        }

        if liveController.isLivePhoto {
            attachLiveLayer(liveController.playerLayer)
        } else {
            detachLiveLayer()
        }
    }

    func resetZoom() {
        if scrollView.zoomScale != 1 {
            scrollView.setZoomScale(1, animated: false)
        }
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        coordinator?.resetZoomReporting()
    }

    func detachLiveLayer() {
        if let attachedLiveLayer, attachedLiveLayer.superlayer === pictureView.layer {
            attachedLiveLayer.removeFromSuperlayer()
        }
        attachedLiveLayer = nil
    }

    private func attachLiveLayer(_ playerLayer: AVPlayerLayer) {
        if playerLayer.superlayer !== pictureView.layer {
            playerLayer.removeFromSuperlayer()
            pictureView.layer.addSublayer(playerLayer)
        }
        attachedLiveLayer = playerLayer
        syncLiveLayerFrame()
    }

    private func syncLiveLayerFrame() {
        guard let attachedLiveLayer, attachedLiveLayer.superlayer === pictureView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        attachedLiveLayer.frame = pictureView.bounds
        CATransaction.commit()
    }

    private func installGesturesIfNeeded() {
        guard !gesturesInstalled, let coordinator else { return }
        gesturesInstalled = true

        let doubleTap = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(PhoneZoombareFotoflaeche.Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        doubleTapGesture = doubleTap

        let singleTap = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(PhoneZoombareFotoflaeche.Coordinator.handleSingleTap)
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)
        singleTapGesture = singleTap

        let longPress = UILongPressGestureRecognizer(
            target: coordinator,
            action: #selector(PhoneZoombareFotoflaeche.Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.3
        longPress.cancelsTouchesInView = false
        longPress.delegate = coordinator
        scrollView.addGestureRecognizer(longPress)
        longPressGesture = longPress

        let dismissPan = UIPanGestureRecognizer(
            target: coordinator,
            action: #selector(PhoneZoombareFotoflaeche.Coordinator.handleDismissPan(_:))
        )
        dismissPan.cancelsTouchesInView = false
        dismissPan.delegate = coordinator
        scrollView.addGestureRecognizer(dismissPan)
        dismissPanGesture = dismissPan
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if fittedFor?.bounds != scrollView.bounds.size {
            fitPicture()
        }
        syncLiveLayerFrame()
    }

    private func fitPicture() {
        let bounds = scrollView.bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        let fitted = PhoneViewerZoomMath.fittedSize(aspectRatio: aspectRatio, in: bounds)
        resetZoom()
        pictureView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        fittedFor = (bounds, aspectRatio)
        centrePicture()
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
        syncLiveLayerFrame()
    }

    func centrePicture() {
        let bounds = scrollView.bounds.size
        let content = pictureView.frame.size
        let horizontal = max(0, (bounds.width - content.width) / 2)
        let vertical = max(0, (bounds.height - content.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }
}

/// Schlanke UIKit-Gestenfläche für Standbilder mit Play-Knopf (pausiertes Video):
/// leitet Einzel-Tipps durch und erkennt vertikales Herunterziehen zum Schließen,
/// ohne SwiftUI-`DragGesture`s auf dem Pager abzulegen.
struct PhoneDismissPanSurface: UIViewRepresentable {
    var onSingleTap: (() -> Void)? = nil
    var onDismissDragChanged: (CGSize) -> Void = { _ in }
    var onDismissDragEnded: (CGSize, CGSize) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PhoneDismissPanSurface
        weak var hostView: UIView?
        private var panRecognizer: UIPanGestureRecognizer?

        init(parent: PhoneDismissPanSurface) {
            self.parent = parent
        }

        func install(on view: UIView) {
            hostView = view
            if parent.onSingleTap != nil {
                let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
                tap.cancelsTouchesInView = false
                view.addGestureRecognizer(tap)
            }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = self
            view.addGestureRecognizer(pan)
            panRecognizer = pan
        }

        @objc private func tapped() {
            parent.onSingleTap?()
        }

        @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
            guard let hostView else { return }
            let translation = recognizer.translation(in: hostView)
            let moved = CGSize(width: translation.x, height: translation.y)
            switch recognizer.state {
            case .began:
                PhoneViewerPagingHelper.cancelAncestorPagingPan(from: hostView)
                parent.onDismissDragChanged(moved)
            case .changed:
                parent.onDismissDragChanged(moved)
            case .ended:
                let vel = recognizer.velocity(in: hostView)
                parent.onDismissDragEnded(moved, CGSize(width: vel.x, height: vel.y))
            case .cancelled, .failed:
                parent.onDismissDragEnded(.zero, .zero)
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === panRecognizer,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let hostView else { return true }
            let velocity = pan.velocity(in: hostView)
            return PhoneViewerZoomMath.shouldBeginDismissPan(
                velocity: velocity,
                isZoomed: false,
                isScrubbing: false
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}
