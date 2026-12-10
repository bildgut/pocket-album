import CoreGraphics
import Foundation

/// A pinch transition between two zoom levels, `progress` of the way from `fromLevel` to `toLevel`.
///
/// The grid stays a single grid of squares scaled about the item under the fingers (`fromAnchor`
/// sliding to `toAnchor`), while the view stays at `fromOffset` and the target level sits at
/// `toOffset`. Shared between macOS and iOS pinch-to-zoom handlers.
struct GridZoomTransition: Equatable, Sendable {
    let fromLevel: Int
    let toLevel: Int
    let fromPitch: CGFloat
    let toPitch: CGFloat
    let fromOffset: CGFloat
    let toOffset: CGFloat
    /// Center of the item under the fingers in screen coordinates at the origin and target levels.
    let fromAnchor: CGPoint
    let toAnchor: CGPoint
    var progress: CGFloat

    /// Ratio between the next level's tile pitch and the current level's tile pitch.
    var ratio: CGFloat { toPitch / fromPitch }

    /// Current scale of the origin level's squares, interpolating from `1` to `ratio`.
    var scale: CGFloat { 1 + progress * (ratio - 1) }

    /// Current screen-space position of the anchored item.
    var anchor: CGPoint {
        CGPoint(
            x: fromAnchor.x + (toAnchor.x - fromAnchor.x) * progress,
            y: fromAnchor.y + (toAnchor.y - fromAnchor.y) * progress
        )
    }

    /// Screen-space frame where a next-level screen-space `rect` should appear.
    func shown(next rect: CGRect) -> CGRect {
        let factor = scale / ratio
        let currentAnchor = anchor
        return CGRect(
            x: currentAnchor.x + (rect.minX - toAnchor.x) * factor,
            y: currentAnchor.y + (rect.minY - toAnchor.y) * factor,
            width: rect.width * factor,
            height: rect.height * factor
        )
    }

    /// Screen-space Y coordinate in the next level corresponding to `height` as currently shown.
    func next(height: CGFloat) -> CGFloat {
        toAnchor.y + (height - anchor.y) * ratio / scale
    }

    /// Content-space vertical span at the next level visible inside `rect` in current content space.
    func nextContent(of rect: CGRect) -> (top: CGFloat, bottom: CGFloat) {
        (next(height: rect.minY - fromOffset) + toOffset,
         next(height: rect.maxY - fromOffset) + toOffset)
    }

    /// Content-space frame where a next-level content `rect` appears in current content space.
    func shown(nextContent rect: CGRect) -> CGRect {
        shown(next: rect.offsetBy(dx: 0, dy: -toOffset)).offsetBy(dx: 0, dy: fromOffset)
    }

    /// Transform for a snapshot image of `size` at the origin level so its tiles align with the next.
    func pictureTransform(size: CGSize) -> CGAffineTransform {
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        let currentAnchor = anchor
        let currentScale = scale
        return CGAffineTransform(
            a: currentScale,
            b: 0,
            c: 0,
            d: currentScale,
            tx: currentAnchor.x - middle.x - currentScale * (fromAnchor.x - middle.x),
            ty: currentAnchor.y - middle.y - currentScale * (fromAnchor.y - middle.y)
        )
    }

    /// Magnification and top-left clip origin for displaying the next level inside an `NSScrollView`.
    var nextMagnified: (magnification: CGFloat, origin: CGPoint) {
        let magnification = scale / ratio
        let currentAnchor = anchor
        return (
            magnification,
            CGPoint(
                x: toAnchor.x - currentAnchor.x / magnification,
                y: toOffset + toAnchor.y - currentAnchor.y / magnification
            )
        )
    }

    /// Magnification and top-left clip origin for displaying the origin level snapshot inside an `NSScrollView`.
    var pictureMagnified: (magnification: CGFloat, origin: CGPoint) {
        let currentAnchor = anchor
        let currentScale = scale
        return (
            currentScale,
            CGPoint(
                x: fromAnchor.x - currentAnchor.x / currentScale,
                y: fromOffset + fromAnchor.y - currentAnchor.y / currentScale
            )
        )
    }
}

/// Critically damped spring settling a pinch transition to `1` (next level) or `0` (origin level)
/// in roughly half a second after the fingers lift.
struct GridZoomSettle: Equatable, Sendable {
    /// Spring stiffness in 1/s.
    static let stiffness: CGFloat = 14
    /// Maximum rubber-band overshoot past the last zoom level.
    static let giveBeyond: CGFloat = 0.08

    let from: CGFloat
    let to: CGFloat
    /// Normalized velocity in levels per second.
    let velocity: CGFloat
    let start: TimeInterval

    /// Decides whether to finish (`1`) or revert (`0`) based on current progress, velocity, and
    /// cancellation state, and returns the resulting spring settle state.
    static func letGo(
        progress: CGFloat,
        scaleVelocity: CGFloat,
        ratio: CGFloat,
        cancelled: Bool,
        at time: TimeInterval
    ) -> GridZoomSettle {
        let denominator = ratio - 1
        let rawVelocity = denominator == 0 ? 0 : scaleVelocity / denominator
        let velocity = min(max(rawVelocity, -8), 8)
        let finishes = !cancelled && progress + velocity * 0.12 > 0.5
        return GridZoomSettle(from: progress, to: finishes ? 1 : 0, velocity: velocity, start: time)
    }

    /// Softens progress beyond `1` at the outermost zoom boundary.
    static func given(_ progress: CGFloat) -> CGFloat {
        progress > 1 ? 1 + min(giveBeyond, (progress - 1) / 4) : progress
    }

    /// Evaluates settled progress at `time`, returning `(progress, done)`.
    func progress(at time: TimeInterval) -> (progress: CGFloat, done: Bool) {
        let elapsed = CGFloat(time - start)
        let away = from - to
        let remaining = (away + (velocity + Self.stiffness * away) * elapsed) * exp(-Self.stiffness * elapsed)
        if elapsed > 0.8 || (elapsed > 0.05 && abs(remaining) < 0.002) {
            return (to, true)
        }
        return (min(max(to + remaining, 0), max(1, from)), false)
    }
}
