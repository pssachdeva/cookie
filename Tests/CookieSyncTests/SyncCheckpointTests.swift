import Testing
import Foundation
import CookieCore
@testable import CookieSync

private let sep24 = CalendarDay(year: 2026, month: 9, day: 24)

@MainActor
struct SyncCheckpointTests {
    private func withTempDir(_ body: (URL) throws -> Void) rethrows {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cookie-sync-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path())
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    /// Sync state that records a server copy and a purge, as a fetch or a
    /// purge would leave it.
    private func stateDescribing(_ item: TaskItem) -> SyncState {
        var state = SyncState()
        state.records[item.id] = SyncState.RecordInfo(systemFields: Data(), server: item)
        state.pendingDeletes = [UUID()]
        return state
    }

    @Test func stateWaitsForATaskFileThatCouldNotBeWritten() throws {
        try withTempDir { dir in
            let stateFile = SyncStateFile(url: dir.appending(path: "sync-state.plist"))
            let taskFile = TaskFile(url: dir.appending(path: "tasks.json"))
            let store = TaskStore()
            let item = store.add("fetched from another device", to: sep24)!
            taskFile.scheduleSave { store.tasks }
            let checkpoint = SyncCheckpoint(stateFile: stateFile, taskFile: taskFile, tasks: { store.tasks })

            // The folder can't be written to, so the task file write fails.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path())
            #expect(!checkpoint.saveNow(stateDescribing(item)))
            #expect(checkpoint.isPending)
            // Queued the ordinary way, it is held back too.
            checkpoint.save(stateDescribing(item))
            TaskFile.queue.sync {}

            // A restart now finds neither file: nothing claims the fetch.
            #expect(stateFile.load().records.isEmpty)
            #expect(stateFile.load().pendingDeletes.isEmpty)

            // Once the task file can be written, both are saved, in order.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path())
            #expect(checkpoint.saveNow(stateDescribing(item)))
            #expect(!checkpoint.isPending)
            #expect(TaskFile(url: taskFile.url).load().map(\.id) == [item.id])
            #expect(stateFile.load().records[item.id] != nil)
        }
    }

    @Test func aQueuedSaveWritesTheTaskFileFirst() throws {
        try withTempDir { dir in
            let stateFile = SyncStateFile(url: dir.appending(path: "sync-state.plist"))
            let taskFile = TaskFile(url: dir.appending(path: "tasks.json"), saveDelay: .seconds(60))
            let store = TaskStore()
            let item = store.add("arrived just now", to: sep24)!
            taskFile.scheduleSave { store.tasks }
            let checkpoint = SyncCheckpoint(stateFile: stateFile, taskFile: taskFile, tasks: { store.tasks })

            checkpoint.save(stateDescribing(item))
            // Off the main thread; once the queue is idle, both are there.
            TaskFile.queue.sync {}
            #expect(TaskFile(url: taskFile.url).load().map(\.id) == [item.id])
            #expect(stateFile.load().records[item.id] != nil)
        }
    }

    @Test func stateIsNeverSavedWhileTaskSavingIsOff() throws {
        try withTempDir { dir in
            let taskURL = dir.appending(path: "tasks.json")
            try Data("{\"version\": 9, \"tasks\": []}".utf8).write(to: taskURL)
            let taskFile = TaskFile(url: taskURL)
            _ = taskFile.load()
            #expect(!taskFile.canSave)
            let stateFile = SyncStateFile(url: dir.appending(path: "sync-state.plist"))
            let checkpoint = SyncCheckpoint(stateFile: stateFile, taskFile: taskFile, tasks: { [] })
            let item = TaskItem(text: "x", day: sep24, order: 0)
            #expect(!checkpoint.saveNow(stateDescribing(item)))
            checkpoint.save(stateDescribing(item))
            TaskFile.queue.sync {}
            #expect(checkpoint.isPending)
            #expect(!FileManager.default.fileExists(atPath: stateFile.url.path()))
        }
    }

    @Test func aBurstBehindASlowWriteSavesOnlyTheNewestState() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cookie-sync-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateFile = SyncStateFile(url: dir.appending(path: "sync-state.plist"))
        let queue = DispatchQueue(label: "test-writes")
        let taskFile = TaskFile(url: dir.appending(path: "tasks.json"), saveDelay: .seconds(60), writeQueue: queue)
        let store = TaskStore()
        let checkpoint = SyncCheckpoint(stateFile: stateFile, taskFile: taskFile, tasks: { store.tasks })

        // A slow disk: nothing on the queue runs until the gate opens.
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }

        // A burst of fetched batches, each saving a newer state.
        var states: [SyncState] = []
        for n in 0..<20 {
            let item = store.add("fetched \(n)", to: sep24)!
            taskFile.scheduleSave { store.tasks }
            states.append(stateDescribing(item))
            checkpoint.save(states[n])
        }
        // One save on its way, one waiting: never a copy per event.
        #expect(checkpoint.queuedSaves == 1)
        gate.signal()
        for _ in 0..<200 where checkpoint.isPending {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!checkpoint.isPending)
        #expect(checkpoint.queuedSaves == 2)
        // The newest state, and every task it describes, are on disk.
        #expect(stateFile.load().pendingDeletes == states[19].pendingDeletes)
        #expect(TaskFile(url: taskFile.url).load().count == 20)
        #expect(!taskFile.hasUnsavedChanges)
    }

    @Test func flushWritesOnlyWhatIsWaiting() throws {
        try withTempDir { dir in
            let stateFile = SyncStateFile(url: dir.appending(path: "sync-state.plist"))
            let taskFile = TaskFile(url: dir.appending(path: "tasks.json"), saveDelay: .seconds(60))
            let store = TaskStore()
            let checkpoint = SyncCheckpoint(stateFile: stateFile, taskFile: taskFile, tasks: { store.tasks })
            let item = TaskItem(text: "x", day: sep24, order: 0)

            // An idle quit writes neither file.
            #expect(checkpoint.flush(stateDescribing(item)))
            #expect(!FileManager.default.fileExists(atPath: stateFile.url.path()))
            #expect(!FileManager.default.fileExists(atPath: taskFile.url.path()))

            // A state that was asked for, and a change, are both written.
            let added = store.add("new", to: sep24)!
            taskFile.scheduleSave { store.tasks }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path())
            checkpoint.save(stateDescribing(added))
            TaskFile.queue.sync {}
            #expect(checkpoint.isPending)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path())
            #expect(checkpoint.flush(stateDescribing(added)))
            #expect(!checkpoint.isPending)
            #expect(stateFile.load().records[added.id] != nil)
            #expect(TaskFile(url: taskFile.url).load().map(\.id) == [added.id])

            // Once both are on disk, another flush writes neither.
            try FileManager.default.removeItem(at: stateFile.url)
            #expect(checkpoint.flush(stateDescribing(added)))
            #expect(!FileManager.default.fileExists(atPath: stateFile.url.path()))
        }
    }
}
