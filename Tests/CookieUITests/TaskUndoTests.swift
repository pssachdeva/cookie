import Testing
import Foundation
import CookieCore
@testable import CookieUI

private let sep24 = CalendarDay(year: 2026, month: 9, day: 24)

@MainActor
struct TaskUndoTests {
    private func undoManager() -> UndoManager {
        let manager = UndoManager()
        manager.groupsByEvent = false
        return manager
    }

    private func step(_ manager: UndoManager, _ body: () -> Void) {
        manager.beginUndoGrouping()
        body()
        manager.endUndoGrouping()
    }

    @Test func anEditCanBeUndoneAndRedoneAgainAndAgain() {
        let store = TaskStore()
        let id = store.add("Gym", to: sep24)!.id
        let manager = undoManager()
        step(manager) { TaskUndo.setText(id, to: "Gym at 7", from: "Gym", in: store, undoManager: manager) }

        for _ in 0..<2 {
            manager.undo()
            #expect(store.task(id)?.text == "Gym")
            #expect(manager.canRedo)
            #expect(manager.redoActionName == "Edit Task")
            manager.redo()
            #expect(store.task(id)?.text == "Gym at 7")
            #expect(manager.canUndo)
        }
    }

    @Test func aDeleteCanBeUndoneAndRedoneAgainAndAgain() {
        let store = TaskStore()
        let id = store.add("Groceries", to: sep24)!.id
        let manager = undoManager()
        step(manager) { TaskUndo.delete(id, in: store, undoManager: manager) }
        #expect(store.activeTasks(on: sep24).isEmpty)

        for _ in 0..<2 {
            manager.undo()
            #expect(store.activeTasks(on: sep24).map(\.id) == [id])
            #expect(manager.redoActionName == "Delete Task")
            manager.redo()
            #expect(store.activeTasks(on: sep24).isEmpty)
            #expect(manager.canUndo)
        }
    }
}
