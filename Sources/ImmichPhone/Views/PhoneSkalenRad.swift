import Foundation
import SwiftUI

/// Reine Mathematik für das horizontale Rast-Skalenrad (`PhoneSkalenRad`).
enum PhoneSkalenRadMath {
    /// Begrenzt auf `range`, rastet optional innerhalb `snapTolerance` auf `neutral`
    /// ein und rundet auf das nächste `step`-Vielfache.
    static func quantized(
        _ value: Double,
        in range: ClosedRange<Double>,
        step: Double,
        neutral: Double? = nil,
        snapTolerance: Double = 0
    ) -> Double {
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        if let neutral, snapTolerance > 0, abs(clamped - neutral) <= snapTolerance {
            return min(max(neutral, range.lowerBound), range.upperBound)
        }
        guard step > 0 else { return clamped }
        let steps = ((clamped - range.lowerBound) / step).rounded()
        let snapped = range.lowerBound + steps * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }

    /// Diskreter Schritt-Index für Haptik-Feedback (genau ein Tick je Rastpunkt).
    static func stepIndex(for value: Double, in range: ClosedRange<Double>, step: Double) -> Int {
        guard step > 0 else { return 0 }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return Int(((clamped - range.lowerBound) / step).rounded())
    }
}

/// Horizontales Kamera-Skalenrad im Stil von Not Boring !Camera:
/// Feine vertikale Striche gleiten unter einem mittigen Akzent-Zeiger vorbei;
/// jeder Rastschritt gibt einen `.selection`-Haptik-Tick.
struct PhoneSkalenRad: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var neutral: Double? = nil
    var snapTolerance: Double = 0
    var format: (Double) -> String = { String(format: "%.2f×", $0) }
    var pointsPerStep: CGFloat = 14

    @State private var dragStartValue: Double? = nil

    private var currentStepIndex: Int {
        PhoneSkalenRadMath.stepIndex(for: value, in: range, step: step)
    }

    private var totalSteps: Int {
        max(1, Int(((range.upperBound - range.lowerBound) / max(step, 0.0001)).rounded()))
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(verbatim: format(value))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(dragStartValue != nil ? Marke.akzent : .primary)

            GeometryReader { geo in
                let centerX = geo.size.width / 2
                let midY = geo.size.height / 2
                let currentOffset = CGFloat((value - range.lowerBound) / max(step, 0.0001)) * pointsPerStep
                let accentColor = Marke.akzent

                ZStack {
                    Canvas { context, size in
                        let halfVisible = Int(ceil((size.width / 2) / pointsPerStep)) + 2
                        let baseIndex = currentStepIndex
                        let minIdx = max(0, baseIndex - halfVisible)
                        let maxIdx = min(totalSteps, baseIndex + halfVisible)

                        for idx in minIdx...maxIdx {
                            let tickX = centerX + CGFloat(idx) * pointsPerStep - currentOffset
                            guard tickX >= -2 && tickX <= size.width + 2 else { continue }

                            let dist = abs(tickX - centerX) / max(size.width / 2, 1)
                            let fade = max(0.12, 1.0 - Double(dist) * 0.85)
                            let isMajor = (idx % 4 == 0) || idx == 0 || idx == totalSteps
                            let tickHeight: CGFloat = isMajor ? 18 : 10
                            let rect = CGRect(
                                x: tickX - (isMajor ? 0.75 : 0.5),
                                y: midY - tickHeight / 2,
                                width: isMajor ? 1.5 : 1.0,
                                height: tickHeight
                            )
                            context.fill(
                                Path(roundedRect: rect, cornerRadius: 0.5),
                                with: .color(.primary.opacity((isMajor ? 0.65 : 0.35) * fade))
                            )
                        }
                    }

                    // Mittiger Zeiger
                    Capsule()
                        .fill(accentColor)
                        .frame(width: 2.5, height: 24)
                        .position(x: centerX, y: midY)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let start = dragStartValue ?? value
                            if dragStartValue == nil {
                                dragStartValue = start
                            }
                            let deltaSteps = Double(-gesture.translation.width / pointsPerStep)
                            let candidate = start + deltaSteps * step
                            value = PhoneSkalenRadMath.quantized(
                                candidate,
                                in: range,
                                step: step,
                                neutral: neutral,
                                snapTolerance: snapTolerance
                            )
                        }
                        .onEnded { _ in
                            dragStartValue = nil
                        }
                )
            }
            .frame(height: 30)
            .sensoryFeedback(.selection, trigger: currentStepIndex)
            .accessibilityRepresentation {
                Slider(value: $value, in: range, step: step)
            }
        }
    }
}
