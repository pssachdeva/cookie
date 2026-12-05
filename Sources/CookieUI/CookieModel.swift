import Foundation
import CookieCore
import CookieSync

/// The app's data, set up the same way on every platform: tasks loaded from
/// the task file and saved back after each change, deleted tasks past their
/// retention purged, and iCloud sync started when the build allows it.
@MainActor
public final class CookieModel {
    public let store: TaskStore
    public let sync: CloudSync?
    private let file: TaskFile?
    /// Set when the task file couldn't be loaded as it is, so changes made
    /// in this run won't be saved. Shown to the person; see `TaskFile.load`.
    public let saveProblem: TaskFile.LoadProblem?
    /// Keeps the store's insertion setting in step with the preference.
    private let insertion: InsertionPreference

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        // COOKIE_SAMPLE_DATA=1 runs on the prototype's sample tasks, in
        // memory only, so trying things out never touches saved tasks.
        if environment["COOKIE_SAMPLE_DATA"] == "1" {
            store = .sample()
            sync = nil
            file = nil
            saveProblem = nil
            insertion = InsertionPreference(store: store)
            return
        }
        let file = TaskFile(url: TaskFile.defaultURL())
        let store = TaskStore(tasks: file.load())

        // iCloud sync needs a build signed with the iCloud entitlement, and
        // stays off for scratch data so test tasks never reach iCloud.
        // Nor while the task file can't be saved: what this run holds isn't
        // the person's whole list, and purges or uploads from it would
        // reach their other devices.
        let syncEnabled = file.canSave
            && CloudSync.isEntitled
            && environment["COOKIE_DATA_DIR"] == nil
            && environment["COOKIE_DISABLE_SYNC"] != "1"
        let sync = syncEnabled ? CloudSync(
            store: store,
            taskFile: file,
            stateURL: file.url.deletingLastPathComponent().appending(path: "sync-state.plist")
        ) : nil

        store.onChange = { [weak store] change in
            guard let store else { return }
            file.scheduleSave { store.tasks }
            if change.origin == .local { sync?.localChange(change.ids) }
        }
        // Before sync starts, which is fine: sync writes the purge down as
        // it happens and deletes those records once it is running.
        if file.canSave { store.purgeDeleted(olderThan: TaskFile.deletedRetention) }
        sync?.start()

        self.store = store
        self.sync = sync
        self.file = file
        self.saveProblem = file.loadProblem
        self.insertion = InsertionPreference(store: store)
    }

    /// Writes any pending save now. Call when the app quits or goes to the
    /// background, where it may be ended without further notice.
    public func flush() {
        // A task checked a moment ago is still rolling off its row and not
        // yet completed in the store, in any window.
        CompletionBatch.flushAll()
        if let sync {
            // The task file, then the sync state that depends on it.
            sync.flush()
        } else {
            file?.flush(store.tasks)
        }
    }

    /// Sends waiting changes to iCloud and returns once that is done.
    public func sendChanges() async {
        await sync?.sendChangesNow()
    }

    /// Asks iCloud for changes, for when the app comes to the front.
    public func fetchChanges() {
        sync?.fetchChanges()
    }
}
