import SwiftUI
import UIKit
import CookieCore
import CookieUI

@main
struct CookieiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = CookieModel()
    @State private var backgroundSend = BackgroundSend()
    @AppStorage("insertAtTop") private var insertAtTop = false

    var body: some Scene {
        WindowGroup {
            DayPlannerView(store: model.store)
                .environment(model.store)
                .environment(\.saveProblem, model.saveProblem)
                .tint(.cookieAccent)
                .onChange(of: insertAtTop, initial: true) { _, top in
                    model.store.insertion = top ? .top : .bottom
                }
                .task {
                    // Silent pushes from CloudKit when another device changes
                    // something; the sync engine picks them up itself.
                    if model.sync != nil {
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // iOS can end a backgrounded app without notice, so write
                // any pending save now.
                model.flush()
                // And send what changed, or the Mac might not see it until
                // the app is next opened.
                if model.sync != nil {
                    backgroundSend.start { [model] in await model.sendChanges() }
                }
            case .active:
                model.fetchChanges()
            default:
                break
            }
        }
    }
}

/// Work that runs on after the app leaves the screen, for as long as iOS
/// allows. If time runs out first, the work is cancelled and the time handed
/// back, as iOS requires.
@MainActor
private final class BackgroundSend {
    /// Which start the current background task and work belong to. A
    /// send cancelled by a newer start still finishes later; it must not
    /// end the newer one's background task.
    private var token = 0
    private var id = UIBackgroundTaskIdentifier.invalid
    private var work: Task<Void, Never>?

    func start(_ body: @escaping @MainActor () async -> Void) {
        // One at a time: a quick return and leave ends the earlier one.
        finish(token, cancelling: true)
        token += 1
        let mine = token
        id = UIApplication.shared.beginBackgroundTask(withName: "Send changes to iCloud") { [weak self] in
            MainActor.assumeIsolated { self?.finish(mine, cancelling: true) }
        }
        work = Task { [weak self] in
            await body()
            self?.finish(mine, cancelling: false)
        }
    }

    private func finish(_ mine: Int, cancelling: Bool) {
        guard mine == token else { return }
        if cancelling { work?.cancel() }
        work = nil
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
