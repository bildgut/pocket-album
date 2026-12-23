import Foundation
import Testing
@testable import ImmichPhone

@Suite("PhoneColorway")
@MainActor
struct PhoneColorwayTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.ralksta.pocketalbum.tests.colorway.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test("Standard-Colorway ist Koralle ohne alternatives App-Icon")
    func defaultColorwayAndIconNames() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PhoneColorwayStore(defaults: defaults)
        #expect(store.active == .koralle)
        #expect(store.syncAppIcon == true)
        #expect(PhoneColorway.koralle.alternateIconName == nil)

        let alternates = PhoneColorway.allCases.compactMap(\.alternateIconName)
        #expect(alternates.count == 4)
        #expect(Set(alternates).count == 4)
    }

    @Test("Auswahl und Icon-Sync bleiben über Store-Instanzen erhalten")
    func persistenceAcrossInstances() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let storeA = PhoneColorwayStore(defaults: defaults)
        storeA.select(.tuerkis, applyIcon: false)
        storeA.setSyncAppIcon(false)

        let storeB = PhoneColorwayStore(defaults: defaults)
        #expect(storeB.active == .tuerkis)
        #expect(storeB.syncAppIcon == false)
    }
}
