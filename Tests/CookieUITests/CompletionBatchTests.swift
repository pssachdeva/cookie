import Testing
import Foundation
import CookieCore
@testable import CookieUI

private let sep24 = CalendarDay(year: 2026, month: 9, day: 24)

@MainActor
struct CompletionBatchTests {
    @Test func eachWindowClearsOnlyItsOwnRows() {
        let store = TaskStore()
        let inMain = store.add("checked in the main window", to: sep24)!.id
        let inPanel = store.add("checked in the menu bar panel", to: sep24)!.id
        let main = CompletionBatch()
        let panel = CompletionBatch()
        main.complete(inMain, in: store, after: 60)
        panel.complete(inPanel, in: store, after: 60)

        // Closing the panel clears its rows, not the main window's, which
        // are still rolling.
        panel.flushNow()
        #expect(store.task(inPanel)?.isCompleted == true)
        #expect(store.task(inMain)?.isCompleted == false)

        // Quitting clears every window's.
        CompletionBatch.flushAll()
        #expect(store.task(inMain)?.isCompleted == true)
    }

    @Test func completionKeepsTheMomentOfTheCheck() {
        let store = TaskStore()
        let first = store.add("first", to: sep24)!.id
        let second = store.add("second", to: sep24)!.id
        let batch = CompletionBatch()
        batch.complete(first, in: store, after: 60)
        batch.complete(second, in: store, after: 60)
        // The rows roll for a while before they clear.
        Thread.sleep(forTimeInterval: 0.05)
        let cleared = Date.now
        batch.flushNow()
        let a = store.task(first)!, b = store.task(second)!
        #expect(a.completedAt! <= b.completedAt!)
        #expect(a.completedAt! < cleared.addingTimeInterval(-0.04))
        // The field time is the check's moment too, not when it was
        // cleared: at most a millisecond on, if the task was made in the
        // same millisecond.
        #expect((0...1).contains(a.fieldTimes.completion.milliseconds - a.completedAt!.milliseconds))
    }
}
