import Testing
import Foundation
import CookieCore
@testable import CookieUI

@MainActor
struct InsertionPreferenceTests {
    @Test func theStoreFollowsThePreference() throws {
        let suite = "cookie-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: InsertionPreference.key)

        let store = TaskStore()
        let preference = InsertionPreference(defaults: defaults, store: store)
        // Read at launch...
        #expect(store.insertion == .top)
        // ...and followed as it changes.
        defaults.set(false, forKey: InsertionPreference.key)
        #expect(store.insertion == .bottom)
        defaults.set(true, forKey: InsertionPreference.key)
        #expect(store.insertion == .top)
        withExtendedLifetime(preference) {}
    }
}
