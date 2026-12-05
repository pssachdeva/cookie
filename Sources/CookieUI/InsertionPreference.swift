import Foundation
import CookieCore

/// Applies the "Add new tasks at the top" setting to the store, once for
/// the whole app: read at launch and followed as it changes, from the
/// Settings window or anywhere else that writes it.
@MainActor
final class InsertionPreference {
    nonisolated static let key = "insertAtTop"

    private var observation: NSKeyValueObservation?

    init(defaults: UserDefaults = .standard, store: TaskStore) {
        observation = defaults.observe(\.insertAtTop, options: [.initial]) { [weak store] defaults, _ in
            let top = defaults.insertAtTop
            let apply = { @MainActor in store?.insertion = top ? .top : .bottom }
            // Changes made in this app arrive on the main thread; one made
            // from outside it (`defaults write`) may not.
            if Thread.isMainThread {
                MainActor.assumeIsolated { apply() }
            } else {
                DispatchQueue.main.async { apply() }
            }
        }
    }
}

extension UserDefaults {
    /// Key-value observable, for `InsertionPreference`.
    @objc dynamic var insertAtTop: Bool {
        bool(forKey: InsertionPreference.key)
    }
}
