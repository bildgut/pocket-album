import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneSkalenRadMath")
struct PhoneSkalenRadTests {

    @Test("quantized klemmt auf Bereich und rundet auf step")
    func clampingAndRounding() {
        #expect(PhoneSkalenRadMath.quantized(0.4, in: 1.0...2.2, step: 0.05) == 1.0)
        #expect(PhoneSkalenRadMath.quantized(3.0, in: 1.0...2.2, step: 0.05) == 2.2)

        let rounded = PhoneSkalenRadMath.quantized(1.23, in: 1.0...2.2, step: 0.05)
        #expect(abs(rounded - 1.25) < 0.0001)
    }

    @Test("Neutral-Snap rastet innerhalb der Toleranz exakt ein")
    func neutralSnap() {
        let snapped = PhoneSkalenRadMath.quantized(1.02, in: 1.0...2.2, step: 0.05, neutral: 1.0, snapTolerance: 0.03)
        #expect(snapped == 1.0)

        let outside = PhoneSkalenRadMath.quantized(1.06, in: 1.0...2.2, step: 0.05, neutral: 1.0, snapTolerance: 0.03)
        #expect(abs(outside - 1.05) < 0.0001)
    }

    @Test("stepIndex zählt diskret hoch")
    func stepIndexProgression() {
        #expect(PhoneSkalenRadMath.stepIndex(for: 1.0, in: 1.0...2.2, step: 0.05) == 0)
        #expect(PhoneSkalenRadMath.stepIndex(for: 1.15, in: 1.0...2.2, step: 0.05) == 3)
        #expect(PhoneSkalenRadMath.stepIndex(for: 2.2, in: 1.0...2.2, step: 0.05) == 24)
        #expect(PhoneSkalenRadMath.stepIndex(for: 0.5, in: 1.0...2.2, step: 0.05) == 0)
    }
}
