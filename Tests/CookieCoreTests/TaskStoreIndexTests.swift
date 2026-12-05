import Testing
import Foundation
@testable import CookieCore

private let sep17 = CalendarDay(year: 2026, month: 9, day: 17)

@MainActor
struct TaskStoreIndexTests {
    @Test func idsSortTheSameAsTheirStrings() {
        // Byte order and string order must agree, or lists whose keys tie
        // would reorder after this change.
        for _ in 0..<2_000 {
            let a = UUID(), b = UUID()
            #expect((a < b) == (a.uuidString < b.uuidString))
        }
    }

    @Test func lookupsStayRightAcrossAddsAndRemovals() {
        let store = TaskStore()
        var ids = (0..<50).map { store.add("task \($0)", to: sep17.adding(days: $0 % 5))!.id }
        let now = Date.now
        for id in ids.prefix(10) { store.delete(id, at: now.addingTimeInterval(-40 * 86_400)) }
        store.purgeDeleted(olderThan: TaskFile.deletedRetention, now: now)
        ids.removeFirst(10)
        store.removeRemote([ids[0]])
        ids.removeFirst()
        let arriving = TaskItem(text: "from elsewhere", day: sep17, order: 99)
        store.applyRemote([arriving])
        ids.append(arriving.id)
        ids.append(store.add("last", to: sep17)!.id)

        #expect(store.tasks.count == ids.count)
        for id in ids {
            #expect(store.task(id)?.id == id)
            #expect(store.task(id) == store.tasks.first { $0.id == id })
        }
        store.updateText(arriving.id, "renamed")
        #expect(store.tasks.first { $0.id == arriving.id }?.text == "renamed")
    }

    @Test func repeatingAChangeChangesNothing() {
        let store = TaskStore()
        let id = store.add("one", to: sep17)!.id
        var changes = 0
        store.onChange = { _ in changes += 1 }
        let first = Date(timeIntervalSince1970: 1_800_000_000)

        store.setCompleted(id, true, at: first)
        store.setCompleted(id, true, at: first + 60)
        #expect(store.task(id)?.completedAt == first)
        store.updateText(id, "one")
        store.updateText(id, "  one \n")
        store.delete(id)
        store.delete(id)
        store.restore(id)
        store.restore(id)
        // complete, delete, restore: one change each.
        #expect(changes == 3)
    }

    @Test func remoteVersionsThatChangeNothingAreNotReported() {
        let store = TaskStore()
        let item = store.add("same everywhere", to: sep17)!
        var reported: [Set<UUID>] = []
        store.onChange = { reported.append($0.ids) }

        store.applyRemote([store.task(item.id)!])
        #expect(reported.isEmpty)

        var newer = store.task(item.id)!
        newer.text = "changed elsewhere"
        newer.touch(.text, at: .now.addingTimeInterval(1))
        let unknown = TaskItem(text: "new elsewhere", day: sep17, order: 9)
        store.applyRemote([store.task(item.id)!, newer, unknown, unknown])
        #expect(reported == [[item.id, unknown.id]])
        #expect(store.tasks.count == 2)
        #expect(store.task(item.id)?.text == "changed elsewhere")
    }

    @Test func tenThousandTasksStayQuick() {
        let days = (0..<365).map { sep17.adding(days: $0 - 180) }
        let tasks = (0..<10_000).map { i in
            TaskItem(text: "task \(i)", day: days[i % days.count], order: Double(i % 7),
                     completedAt: i % 3 == 0 ? Date(timeIntervalSince1970: 1_800_000_000 + Double(i)) : nil)
        }
        let store = TaskStore(tasks: tasks)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            // What sync does for a full fetch: find every task by ID, and
            // merge every record back in.
            for task in tasks { _ = store.task(task.id) }
            store.applyRemote(tasks)
            // What one render of a day's list asks for.
            _ = store.activeTasks(on: sep17)
            _ = store.completedTasks(on: sep17)
            _ = store.earlierUnfinished(before: sep17)
        }
        // A linear lookup per task took over 3 s at this size.
        #expect(elapsed < .seconds(1))
    }
}
