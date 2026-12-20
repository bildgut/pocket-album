import Foundation
import Testing
import UIKit
@testable import ImmichPhone

@Suite("OnboardingSzenen")
struct OnboardingSzenenTests {
    @Test("Alle kuratierten Onboarding-Fotos laden aus dem App-Bundle")
    func onboardingFotosLadenAusBundle() {
        for szene in OnboardingSzene.allCases {
            let assetName = szene.assetName(stellung: 0)
            let image = UIImage(named: assetName)
            #expect(image != nil, "Onboarding-Asset fehlt: \(assetName)")
        }

        let altSzenen: [OnboardingSzene] = [.berge, .sonnenuntergang, .portraet]
        for szene in altSzenen {
            let assetName = szene.assetName(stellung: 1)
            let image = UIImage(named: assetName)
            #expect(image != nil, "Onboarding-Alt-Asset fehlt: \(assetName)")
        }
    }
}
