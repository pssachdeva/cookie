import CloudKit
import CookieCore
import OSLog
import Security

/// Sync diagnostics. Follow with:
/// `log stream --predicate 'subsystem == "com.psachdeva.cookie"' --info`
private let log = Logger(subsystem: "com.psachdeva.cookie", category: "sync")

/// Keeps the task store in step with the user's private iCloud database
/// through `CKSyncEngine`. The local task file stays the source the app
/// reads from, so everything works offline; this layer uploads local
/// changes, merges in changes from other devices field by field, and
/// removes tasks another device has purged.
@MainActor
public final class CloudSync: CKSyncEngineDelegate {
    public nonisolated static let containerIdentifier = "iCloud.com.psachdeva.cookie"

    private let store: TaskStore
    private let database: CKDatabase
    /// Saves sync state only once the task file holds what it describes.
    private let checkpoint: SyncCheckpoint
    private var state: SyncState
    private var engine: CKSyncEngine?
    private var pendingSend: Task<Void, Never>?

    /// `taskFile` is where `store` is saved; sync state is only ever
    /// written after it.
    public init(store: TaskStore, taskFile: TaskFile, stateURL: URL) {
        self.store = store
        self.database = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
        let stateFile = SyncStateFile(url: stateURL)
        self.checkpoint = SyncCheckpoint(stateFile: stateFile, taskFile: taskFile, tasks: { [unowned store] in store.tasks })
        self.state = stateFile.load()
    }

    /// True when this build is signed with the iCloud entitlement. Script
    /// builds aren't, and CloudKit would refuse (or crash) without it.
    public static var isEntitled: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let services = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.icloud-services" as CFString, nil
              ) as? [String]
        else { return false }
        return services.contains("CloudKit")
        #else
        // iOS can't read its own entitlements, and App Store and TestFlight
        // builds carry no provisioning profile to read them from. The Xcode
        // target writes the container into Info.plist instead, only when it
        // signs the build with the iCloud entitlement (never unsigned, and
        // never in the simulator, which keeps its own local tasks).
        return isEntitled(infoPlistContainer: Bundle.main.object(forInfoDictionaryKey: infoPlistContainerKey))
        #endif
    }

    /// The Info.plist key the iOS target sets to the container it is signed
    /// for.
    public nonisolated static let infoPlistContainerKey = "CookieCloudKitContainer"

    /// Whether an Info.plist value for `infoPlistContainerKey` grants this
    /// app's container: missing or empty (an unsigned or simulator build)
    /// does not.
    public nonisolated static func isEntitled(infoPlistContainer value: Any?) -> Bool {
        (value as? String) == containerIdentifier
    }

    public func start() {
        guard engine == nil else { return }
        // A task that is in the store is not purged, whatever was recorded.
        state.pendingDeletes.subtract(store.tasks.map(\.id))
        // One comparison of the store with what the server is known to
        // hold serves all three steps: forgetting lost tasks doesn't touch
        // what is in the store, and catching up doesn't change what needs
        // sending (merging in the server's copy again changes nothing).
        let plan = SyncPlan.startup(
            tasks: store.tasks, records: state.records, pendingDeletes: state.pendingDeletes
        )
        let refetch = forgetLostTasks(plan.orphans)
        catchUpWithKnownServerCopies(plan.stale)
        let firstRun = state.engine == nil
        let engine = CKSyncEngine(CKSyncEngine.Configuration(
            database: database, stateSerialization: state.engine, delegate: self
        ))
        self.engine = engine
        if firstRun {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: TaskRecord.zoneID))])
        }
        queue(plan)
        log.notice("started; firstRun=\(firstRun) pendingRecords=\(engine.state.pendingRecordZoneChanges.count) pendingDatabase=\(engine.state.pendingDatabaseChanges.count)")
        // The engine's own scheduler can wait minutes; the spec wants
        // changes across within seconds, so send right away.
        scheduleSend(after: 0)
        if refetch { fetchChanges() }
    }

    /// Looks for tasks the server is known to hold that the store has lost
    /// without purging them: the task file was removed, couldn't be read,
    /// or was restored from an older copy. Their records are left alone and
    /// the engine's place in the server's history is dropped, so it fetches
    /// everything again and the tasks come back. Returns whether it did.
    private func forgetLostTasks(_ lost: Set<UUID>) -> Bool {
        guard !lost.isEmpty else { return false }
        log.error("\(lost.count) synced tasks are missing from the task file; fetching them again")
        for id in lost { state.records[id] = nil }
        state.engine = nil
        saveState()
        return true
    }

    /// Merges in the server copies already on hand where the store is
    /// behind them: a task file restored from an older copy. Done before
    /// anything is queued, so what is sent is never older than what the
    /// server already has.
    private func catchUpWithKnownServerCopies(_ stale: Set<UUID>) {
        guard !stale.isEmpty else { return }
        log.notice("\(stale.count) tasks in the task file are older than the server's copies; merging those in")
        store.applyRemote(stale.compactMap { state.records[$0]?.server })
        saveState()
    }

    /// Queues local changes for upload. Called for every local store change,
    /// including the purge of old deleted tasks, which runs before `start`.
    public func localChange(_ ids: Set<UUID>) {
        // A task that has left the store was purged. Write that down first:
        // it is the only thing that ever deletes a record, and it has to
        // outlast a quit before the delete is sent.
        let purged = ids.filter { store.task($0) == nil && state.records[$0] != nil }
        if !purged.isEmpty {
            state.pendingDeletes.formUnion(purged)
            saveState()
        }
        guard let engine else { return }
        engine.state.add(pendingRecordZoneChanges: ids.compactMap { id in
            let recordID = TaskRecord.recordID(for: id)
            if store.task(id) != nil { return .saveRecord(recordID) }
            return state.pendingDeletes.contains(id) ? .deleteRecord(recordID) : nil
        })
        // Short debounce so a burst of edits goes up as one batch.
        scheduleSend(after: 0.5)
    }

    /// Sends pending changes after `delay`, replacing any send already
    /// waiting. The engine retries on its own if the send fails.
    private func scheduleSend(after delay: TimeInterval) {
        pendingSend?.cancel()
        pendingSend = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
            }
            guard let engine = self?.engine else { return }
            do {
                try await engine.sendChanges()
            } catch {
                log.error("sendChanges failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Sends what is waiting now and returns once it is sent (or failed,
    /// or the calling task was cancelled). For the iPhone on its way to the
    /// background, where a later send might not come until it is opened.
    public func sendChangesNow() async {
        pendingSend?.cancel()
        guard let engine else { return }
        do {
            try await engine.sendChanges()
        } catch {
            log.error("sendChanges failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Asks the server for changes now, rather than waiting for a push.
    public func fetchChanges() {
        guard let engine else { return }
        Task {
            do {
                try await engine.fetchChanges()
            } catch {
                log.error("fetchChanges failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        // Anything queued while the app was in the background goes now too.
        scheduleSend(after: 0)
    }

    /// Compares the store against what the server is known to have, and
    /// queues whatever differs. Covers the first sync, and any change made
    /// just before a quit or crash that didn't make it into the saved queue.
    /// Deletes come only from recorded purges, never from a task being
    /// absent from the store.
    private func queueUnsyncedChanges() {
        queue(SyncPlan.startup(
            tasks: store.tasks, records: state.records, pendingDeletes: state.pendingDeletes
        ))
    }

    private func queue(_ plan: SyncPlan.Startup) {
        guard let engine else { return }
        engine.state.add(pendingRecordZoneChanges:
            plan.saves.map { .saveRecord(TaskRecord.recordID(for: $0)) }
                + plan.deletes.map { .deleteRecord(TaskRecord.recordID(for: $0)) }
        )
    }

    /// Drops everything known about the server's records, for when they
    /// belong to another account or the zone is gone.
    private func forgetServerRecords() {
        state.records = [:]
        state.pendingDeletes = []
    }

    // MARK: CKSyncEngineDelegate

    nonisolated public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await handle(event)
    }

    nonisolated public func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { recordID in
            await self.recordToSave(recordID)
        }
    }

    // MARK: Events

    private func handle(_ event: CKSyncEngine.Event) {
        switch event {
        case .stateUpdate(let update):
            state.engine = update.stateSerialization
            saveState()

        case .accountChange(let change):
            log.notice("account change: \(String(describing: change.changeType), privacy: .public)")
            switch change.changeType {
            case .signIn:
                // Upload everything to the new account.
                forgetServerRecords()
                engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: TaskRecord.zoneID))])
                queueUnsyncedChanges()
            case .signOut, .switchAccounts:
                // Tasks stay on this Mac; only the link to the old account's
                // records is dropped. A new sign-in uploads them afresh.
                forgetServerRecords()
            @unknown default:
                break
            }
            saveState()

        case .fetchedDatabaseChanges(let changes):
            // The zone was deleted elsewhere (another device reset, or iCloud
            // data cleared in Settings). Keep this Mac's tasks and upload
            // them again rather than erasing anything on a remote signal.
            if changes.deletions.contains(where: { $0.zoneID == TaskRecord.zoneID }) {
                forgetServerRecords()
                engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: TaskRecord.zoneID))])
                queueUnsyncedChanges()
                saveState()
            }

        case .fetchedRecordZoneChanges(let changes):
            guard !changes.modifications.isEmpty || !changes.deletions.isEmpty else { break }
            log.notice("fetched \(changes.modifications.count) modified, \(changes.deletions.count) deleted")
            var incoming: [TaskItem] = []
            for modification in changes.modifications {
                let record = modification.record
                guard let item = TaskRecord.item(from: record) else { continue }
                // Purged here, with its delete on the way: don't bring it back.
                guard !state.pendingDeletes.contains(item.id) else { continue }
                remember(record, as: item)
                incoming.append(item)
            }
            let deleted = Set(changes.deletions.compactMap { TaskRecord.taskID(of: $0.recordID) })
            for id in deleted { forget(id) }
            store.applyRemote(incoming)
            store.removeRemote(deleted)
            // Merging can leave this side holding something the server
            // lacks; make sure that goes up even if the saved queue lost it.
            let ahead = incoming.filter { item in
                store.task(item.id).map { SyncPlan.needsUpload(local: $0, server: item) } ?? false
            }
            if !ahead.isEmpty {
                engine?.state.add(pendingRecordZoneChanges: ahead.map { .saveRecord(TaskRecord.recordID(for: $0.id)) })
                scheduleSend(after: 0.5)
            }
            saveState()

        case .sentDatabaseChanges(let sent):
            log.notice("sent database changes: \(sent.savedZones.count) zones saved, \(sent.failedZoneSaves.count) failed")
            for failure in sent.failedZoneSaves {
                log.error("zone save failed: \(failure.error.localizedDescription, privacy: .public)")
            }

        case .sentRecordZoneChanges(let sent):
            log.notice("sent: \(sent.savedRecords.count) saved, \(sent.deletedRecordIDs.count) deleted, \(sent.failedRecordSaves.count) failed saves, \(sent.failedRecordDeletes.count) failed deletes")
            for record in sent.savedRecords {
                if let item = TaskRecord.item(from: record) { remember(record, as: item) }
            }
            for recordID in sent.deletedRecordIDs {
                if let id = TaskRecord.taskID(of: recordID) { forget(id) }
            }
            for (recordID, error) in sent.failedRecordDeletes {
                // Already gone from the server, which is what was wanted.
                // Other failures stay recorded and are sent again.
                guard error.code == .unknownItem || error.code == .zoneNotFound,
                      let id = TaskRecord.taskID(of: recordID) else { continue }
                forget(id)
            }
            handleFailedSaves(sent.failedRecordSaves)
            saveState()

        default:
            break
        }
    }

    private func handleFailedSaves(_ failures: [CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave]) {
        var retry: [CKSyncEngine.PendingRecordZoneChange] = []
        var needsZone = false
        for failure in failures {
            let recordID = failure.record.recordID
            guard let id = TaskRecord.taskID(of: recordID) else { continue }
            switch failure.error.code {
            case .serverRecordChanged:
                // Another device saved first: merge its version in, then
                // send the result if it still differs from the server's.
                guard let server = failure.error.serverRecord,
                      let item = TaskRecord.item(from: server) else { continue }
                remember(server, as: item)
                store.applyRemote([item])
                if let merged = store.task(id), SyncPlan.needsUpload(local: merged, server: item) {
                    retry.append(.saveRecord(recordID))
                }
            case .zoneNotFound:
                needsZone = true
                state.records[id] = nil
                retry.append(.saveRecord(recordID))
            case .unknownItem:
                // The server lost the record; send it as new.
                state.records[id] = nil
                retry.append(.saveRecord(recordID))
            default:
                // Network, throttling, and account errors are retried by the
                // engine on its own schedule.
                log.error("save failed (\(failure.error.code.rawValue)): \(failure.error.localizedDescription, privacy: .public)")
            }
        }
        if needsZone {
            engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: TaskRecord.zoneID))])
        }
        engine?.state.add(pendingRecordZoneChanges: retry)
        // Promptly, rather than on the engine's own schedule, which can wait
        // minutes: these are merges another device is waiting to see.
        if !retry.isEmpty || needsZone { scheduleSend(after: 0.5) }
    }

    /// The record to upload for a pending save, built on the server's last
    /// copy when there is one. Nil (and dropped from the queue) when the
    /// task no longer exists locally.
    private func recordToSave(_ recordID: CKRecord.ID) -> CKRecord? {
        guard let id = TaskRecord.taskID(of: recordID), let task = store.task(id) else {
            engine?.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            return nil
        }
        let record = state.records[id].flatMap { CKRecord.fromSystemFields($0.systemFields) }
            ?? CKRecord(recordType: TaskRecord.recordType, recordID: recordID)
        TaskRecord.fill(record, from: task)
        return record
    }

    private func remember(_ record: CKRecord, as item: TaskItem) {
        state.records[item.id] = SyncState.RecordInfo(
            systemFields: record.encodedSystemFields,
            server: item
        )
    }

    /// The server no longer has this task's record.
    private func forget(_ id: UUID) {
        state.records[id] = nil
        state.pendingDeletes.remove(id)
    }

    /// Writes the task file, then the sync state, off the main thread. If
    /// the task file can't be written, the state isn't either: it would
    /// record server copies, purges, and the engine's place in the server's
    /// history for changes the task file doesn't hold, and a restart would
    /// lose them. The state is saved at the next chance instead.
    private func saveState() {
        checkpoint.save(state)
    }

    /// Saves the task file and then the sync state now, and waits. Called
    /// at quit and on the way to the background.
    public func flush() {
        checkpoint.flush(state)
    }
}

/// Saves sync state behind the task file: on the task file's queue, after
/// the task file write that brings it up to date, and only if that write
/// worked (or had nothing to write).
@MainActor
final class SyncCheckpoint {
    private let stateFile: SyncStateFile
    private let taskFile: TaskFile
    private let tasks: () -> [TaskItem]
    /// Counts save requests; `savedRequest` is the newest whose state is
    /// known to be on disk.
    private var requested = 0
    private var savedRequest = 0

    init(stateFile: SyncStateFile, taskFile: TaskFile, tasks: @escaping () -> [TaskItem]) {
        self.stateFile = stateFile
        self.taskFile = taskFile
        self.tasks = tasks
    }

    /// Whether the newest state asked for isn't known to be on disk: still
    /// being written, or held back by a task file that couldn't be.
    var isPending: Bool { requested != savedRequest }

    /// Whether a save is on the task file's queue and not yet reported back.
    private var isSaving = false
    /// The newest state asked for while a save was on its way. A burst of
    /// events (a large fetch on a slow disk) replaces it rather than
    /// queueing a full copy of the state per event.
    private var waiting: (state: SyncState, request: Int)?
    /// Saves started from `save`, for tests.
    private(set) var queuedSaves = 0

    /// Saves `state` behind the task file, off the main thread. At most one
    /// save is on its way; a newer state waits for it, replacing any that
    /// was already waiting.
    func save(_ state: SyncState) {
        requested += 1
        guard taskFile.canSave else { return }
        if isSaving {
            waiting = (state, requested)
        } else {
            start(state, request: requested)
        }
    }

    private func start(_ state: SyncState, request: Int) {
        isSaving = true
        queuedSaves += 1
        // The task list is taken when the save starts, so it is never older
        // than the state, which was taken when it was asked for.
        let write = taskFile.takeWrite(tasks())
        let stateFile = stateFile
        taskFile.writeQueue.async {
            let tasksSaved = write?.perform() ?? true
            let stateSaved = tasksSaved && stateFile.save(state)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let write { self.taskFile.finish(write, saved: tasksSaved) }
                    if stateSaved { self.savedRequest = max(self.savedRequest, request) }
                    self.isSaving = false
                    if let next = self.waiting {
                        self.waiting = nil
                        self.start(next.state, request: next.request)
                    }
                }
            }
        }
    }

    /// At quit or on the way to the background: writes the task file if it
    /// has unsaved changes, then `state` if a save of it isn't known to be
    /// on disk, and waits. An idle quit writes neither. Returns whether
    /// both are now on disk.
    @discardableResult
    func flush(_ state: SyncState) -> Bool {
        guard taskFile.flush(tasks()) else { return false }
        guard isPending else { return true }
        waiting = nil
        let stateFile = stateFile
        guard taskFile.writeQueue.sync(execute: { stateFile.save(state) }) else { return false }
        savedRequest = requested
        return true
    }

    /// Saves the task file and then `state` now, after anything already
    /// queued, and waits. Returns whether the state was saved. Replaces any
    /// state waiting to be saved, which is older.
    @discardableResult
    func saveNow(_ state: SyncState) -> Bool {
        requested += 1
        waiting = nil
        guard taskFile.flush(tasks()) else { return false }
        let stateFile = stateFile
        guard taskFile.writeQueue.sync(execute: { stateFile.save(state) }) else { return false }
        savedRequest = requested
        return true
    }
}
