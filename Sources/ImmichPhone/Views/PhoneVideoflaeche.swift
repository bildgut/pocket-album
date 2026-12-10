import AVFoundation
import SwiftUI
import UIKit

/// Das nackte Videobild eines `AVPlayer` — ohne Transportleiste, ohne
/// Einblendungen, ohne alles.
///
/// **Warum nicht `VideoPlayer` aus AVKit.** Der bringt eine Transportleiste
/// mit, die sich weder abschalten noch dauerhaft verbergen lässt. Auf dem
/// Zweitbildschirm wäre das ein Bild von einer Bedienung, die niemand berühren
/// kann (`windowExternalDisplayNonInteractive`), und auf dem Telefon ersetzt
/// unsere eigene zoombare `AVPlayerLayer`-Fläche + `PhoneVideoBar` AVKit.
///
/// **`.resizeAspect`, nicht `.resizeAspectFill`** — dieselbe Überlegung wie
/// beim Foto in `PhoneZweitbildschirmView`: Auf einem Fernseher zählt das
/// ganze Bild, und schwarze Balken sind auf schwarzem Grund nicht zu sehen.
/// Ein beschnittenes Hochformatvideo verlöre Köpfe.
struct PhoneVideoflaeche: UIViewRepresentable {

    let spieler: AVPlayer

    func makeUIView(context: Context) -> PhoneVideoflaechenAnsicht {
        let ansicht = PhoneVideoflaechenAnsicht()
        ansicht.backgroundColor = .black
        ansicht.spielerEbene.videoGravity = .resizeAspect
        ansicht.spielerEbene.player = spieler
        return ansicht
    }

    func updateUIView(_ ansicht: PhoneVideoflaechenAnsicht, context: Context) {
        // Identitätsvergleich, nicht bedingungsloses Zuweisen: `AVPlayerLayer`
        // baut beim Setzen von `player` seine Wiedergabekette neu auf.
        if ansicht.spielerEbene.player !== spieler {
            ansicht.spielerEbene.player = spieler
        }
    }

    /// Beim Abbau die Ebene vom Player lösen.
    static func dismantleUIView(_ ansicht: PhoneVideoflaechenAnsicht, coordinator: ()) {
        ansicht.spielerEbene.player = nil
    }
}

/// Eine `UIView`, deren Ebene eine `AVPlayerLayer` **ist**.
///
/// Der Umweg über `layerClass` statt einer als Unterebene eingehängten
/// `AVPlayerLayer` spart das Nachführen von Hand: Die Ebene bekommt die
/// Abmessungen der Ansicht vom Layoutsystem, ohne dass irgendwo ein
/// `layoutSubviews` `frame` schreiben müsste.
final class PhoneVideoflaechenAnsicht: UIView {

    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var spielerEbene: AVPlayerLayer {
        // swiftlint:disable:next force_cast
        layer as! AVPlayerLayer
    }

    private var zuletztProtokolliert: CGRect = .null

    override func layoutSubviews() {
        super.layoutSubviews()
        let bildRahmen = spielerEbene.videoRect
        guard bildRahmen != zuletztProtokolliert, bildRahmen.width > 0 else { return }
        zuletztProtokolliert = bildRahmen
        let massstab = spielerEbene.contentsScale
        let quelle = spielerEbene.player?.currentItem?.presentationSize ?? .zero
        AppLogger.app.info(
            "Videofläche: Ebene \(Int(self.bounds.width), privacy: .public)x\(Int(self.bounds.height), privacy: .public) pt bei contentsScale \(massstab, privacy: .public), Videobild \(Int(bildRahmen.width * massstab), privacy: .public)x\(Int(bildRahmen.height * massstab), privacy: .public) px, Quelle \(Int(quelle.width), privacy: .public)x\(Int(quelle.height), privacy: .public) px"
        )
    }
}

/// Zoom- und schwenkbare Videofläche auf Basis von `PhoneVideoflaechenAnsicht` (`AVPlayerLayer`)
/// in einem `UIScrollView` (Pinch-to-Zoom 1…8×, Double-Tap-Zoom, Pan im gezoomten Zustand,
/// Pinch-Out `< 0,8×` zum Schließen sowie Single-Tap zum Ein-/Ausblenden der Steuerung).
struct PhoneZoombareVideoflaeche: UIViewRepresentable {
    let spieler: AVPlayer
    var posterImage: UIImage?
    var isScrubbing: Bool = false
    var onSingleTap: () -> Void = {}
    var onZoomChanged: (Bool) -> Void = { _ in }
    var onPinchCloseChanged: (CGFloat?) -> Void = { _ in }
    var onPinchCloseEnded: (CGFloat) -> Bool = { _ in false }
    var onDismissDragChanged: (CGSize) -> Void = { _ in }
    var onDismissDragEnded: (CGSize, CGSize) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> PhoneZoomVideoContainerView {
        let view = PhoneZoomVideoContainerView()
        view.coordinator = context.coordinator
        view.configure(player: spieler, poster: posterImage)
        return view
    }

    func updateUIView(_ view: PhoneZoomVideoContainerView, context: Context) {
        context.coordinator.parent = self
        view.configure(player: spieler, poster: posterImage)
    }

    static func dismantleUIView(_ view: PhoneZoomVideoContainerView, coordinator: Coordinator) {
        view.detachPlayer()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: PhoneZoombareVideoflaeche
        weak var containerView: PhoneZoomVideoContainerView?
        private var lastZoomedIn = false

        init(parent: PhoneZoombareVideoflaeche) {
            self.parent = parent
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            containerView?.stageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            containerView?.centreStage()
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

        @objc func handleSingleTap() {
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = containerView?.scrollView,
                  let stageView = containerView?.stageView else { return }
            if scrollView.zoomScale > 1.01 {
                scrollView.setZoomScale(1, animated: true)
                return
            }
            let rect = PhoneViewerZoomMath.doubleTapZoomRect(
                tapPoint: recognizer.location(in: stageView),
                fittedSize: stageView.bounds.size,
                viewportSize: scrollView.bounds.size,
                maxZoom: scrollView.maximumZoomScale
            )
            guard !rect.isEmpty else { return }
            scrollView.zoom(to: rect, animated: true)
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

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let containerView,
                  gestureRecognizer === containerView.dismissPanGesture,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return true
            }
            return PhoneViewerZoomMath.shouldBeginDismissPan(
                velocity: pan.velocity(in: containerView),
                isZoomed: containerView.scrollView.zoomScale > 1.01,
                isScrubbing: parent.isScrubbing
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

final class PhoneZoomVideoContainerView: UIView {
    static let maximumZoom: CGFloat = 8

    let scrollView = UIScrollView()
    let stageView = UIView()
    let posterView = UIImageView()
    let videoView = PhoneVideoflaechenAnsicht()
    private(set) var dismissPanGesture: UIPanGestureRecognizer?

    weak var coordinator: PhoneZoombareVideoflaeche.Coordinator? {
        didSet {
            coordinator?.containerView = self
            scrollView.delegate = coordinator
        }
    }

    private var presentationObserver: NSKeyValueObservation?
    private weak var observedPlayer: AVPlayer?
    private var aspectRatio: CGFloat = 16.0 / 9.0
    private var hasKnownAspectRatio = false
    private var fittedFor: (bounds: CGSize, aspectRatio: CGFloat)?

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

        stageView.backgroundColor = .clear
        scrollView.addSubview(stageView)

        posterView.contentMode = .scaleAspectFit
        posterView.clipsToBounds = true
        posterView.frame = stageView.bounds
        posterView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stageView.addSubview(posterView)

        videoView.backgroundColor = .clear
        videoView.spielerEbene.videoGravity = .resizeAspect
        videoView.frame = stageView.bounds
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stageView.addSubview(videoView)
    }

    required init?(coder: NSCoder) { nil }

    private var gesturesInstalled = false

    func configure(player: AVPlayer, poster: UIImage?) {
        if !gesturesInstalled, let coordinator {
            gesturesInstalled = true
            let doubleTap = UITapGestureRecognizer(
                target: coordinator,
                action: #selector(PhoneZoombareVideoflaeche.Coordinator.handleDoubleTap(_:))
            )
            doubleTap.numberOfTapsRequired = 2
            scrollView.addGestureRecognizer(doubleTap)

            let singleTap = UITapGestureRecognizer(
                target: coordinator,
                action: #selector(PhoneZoombareVideoflaeche.Coordinator.handleSingleTap)
            )
            singleTap.numberOfTapsRequired = 1
            singleTap.require(toFail: doubleTap)
            scrollView.addGestureRecognizer(singleTap)

            let dismissPan = UIPanGestureRecognizer(
                target: coordinator,
                action: #selector(PhoneZoombareVideoflaeche.Coordinator.handleDismissPan(_:))
            )
            dismissPan.cancelsTouchesInView = false
            dismissPan.delegate = coordinator
            scrollView.addGestureRecognizer(dismissPan)
            dismissPanGesture = dismissPan
        }

        if posterView.image !== poster {
            posterView.image = poster
            if !hasKnownAspectRatio, let poster, poster.size.height > 0 {
                updateAspectRatio(poster.size.width / poster.size.height)
            }
        }

        if videoView.spielerEbene.player !== player {
            videoView.spielerEbene.player = player
        }

        if observedPlayer !== player {
            observedPlayer = player
            presentationObserver?.invalidate()
            presentationObserver = nil
            if let item = player.currentItem {
                // KVO-Wert immer direkt vom beobachteten Objekt lesen (CLAUDE.md).
                presentationObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] observed, _ in
                    let size = observed.presentationSize
                    Task { @MainActor [weak self] in
                        guard let self, size.width > 0, size.height > 0 else { return }
                        self.hasKnownAspectRatio = true
                        self.updateAspectRatio(size.width / size.height)
                    }
                }
            }
        }
    }

    func detachPlayer() {
        presentationObserver?.invalidate()
        presentationObserver = nil
        observedPlayer = nil
        videoView.spielerEbene.player = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if fittedFor?.bounds != scrollView.bounds.size {
            fitStage()
        }
    }

    private func updateAspectRatio(_ newRatio: CGFloat) {
        let clamped = max(0.01, newRatio)
        guard abs(clamped - aspectRatio) > 0.01 || fittedFor == nil else { return }
        aspectRatio = clamped
        if scrollView.zoomScale <= 1.01 {
            fitStage()
        }
    }

    private func fitStage() {
        let bounds = scrollView.bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        let ratio = max(0.01, aspectRatio)
        var fitted = CGSize(width: bounds.width, height: bounds.width / ratio)
        if fitted.height > bounds.height {
            fitted = CGSize(width: bounds.height * ratio, height: bounds.height)
        }
        if scrollView.zoomScale != 1 {
            scrollView.setZoomScale(1, animated: false)
        }
        stageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        fittedFor = (bounds, aspectRatio)
        centreStage()
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
    }

    func centreStage() {
        let bounds = scrollView.bounds.size
        let content = stageView.frame.size
        let horizontal = max(0, (bounds.width - content.width) / 2)
        let vertical = max(0, (bounds.height - content.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }
}
