import Testing
import Foundation
@testable import CookieCore

private let sep17 = CalendarDay(year: 2026, month: 9, day: 17)
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let taskID = UUID()

/// One task as last changed at `t0`, for building diverging versions.
private func base() -> TaskItem {
    TaskItem(id: taskID, text: "original", day: sep17, order: 1, createdAt: t0, modifiedAt: t0)
}

struct MergeTests {
    @Test func differentFieldsChangedOnEachSideBothSurvive() {
        var mac = base()
        mac.text = "edited on Mac"
        mac.touch(.text, at: t0 + 10)
        var phone = base()
        phone.completedAt = t0 + 20
        phone.touch(.completion, at: t0 + 20)

        for merged in [mac.merged(with: phone), phone.merged(with: mac)] {
            #expect(merged.text == "edited on Mac")
            #expect(merged.isCompleted)
            #expect(merged.modifiedAt == t0 + 20)
        }
    }

    @Test func mergeGivesOneResultInAnyOrder() {
        // Three devices rename the task within three milliseconds. With a
        // tolerance, neighbors tied and the result depended on the order
        // the versions met in; whole milliseconds order them strictly.
        func renamed(_ text: String, afterMilliseconds ms: Double) -> TaskItem {
            var item = base()
            item.text = text
            item.touch(.text, at: t0 + ms / 1000)
            return item
        }
        let versions = [renamed("z", afterMilliseconds: 10), renamed("m", afterMilliseconds: 12), renamed("a", afterMilliseconds: 13)]
        let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        for order in orders {
            let folded = order.dropFirst().reduce(versions[order[0]]) { $0.merged(with: versions[$1]) }
            #expect(folded.text == "a")
            #expect(folded.hasSameContent(as: versions[2]))
        }
        // Grouped either way.
        let left = versions[0].merged(with: versions[1]).merged(with: versions[2])
        let right = versions[0].merged(with: versions[1].merged(with: versions[2]))
        #expect(left.hasSameContent(as: right))
    }

    @MainActor @Test func aChangeHereBeatsAFieldFromAClockThatRunsAhead() {
        let store = TaskStore(tasks: [base()])
        var remote = base()
        remote.text = "from a fast clock"
        remote.touch(.text, at: .now.addingTimeInterval(3600))
        store.applyRemote([remote])

        store.updateText(taskID, "edited here")
        let local = store.task(taskID)!
        #expect(local.fieldTimes.text.milliseconds > remote.fieldTimes.text.milliseconds)
        // The remote version arriving again doesn't undo the edit.
        #expect(local.merged(with: remote).text == "edited here")
        #expect(remote.merged(with: local).text == "edited here")
    }

    @MainActor @Test func aCheckIsStampedWhenItWasMade() {
        let store = TaskStore(tasks: [base()])
        let checkedAt = t0 + 100
        store.setCompleted(taskID, true, at: checkedAt)
        store.delete(taskID, at: checkedAt + 5)
        let task = store.task(taskID)!
        #expect(task.fieldTimes.completion == checkedAt)
        #expect(task.completedAt == checkedAt)
        #expect(task.fieldTimes.deletion == checkedAt + 5)
    }

    @Test func sameFieldLaterChangeWins() {
        var a = base()
        a.text = "earlier"
        a.touch(.text, at: t0 + 10)
        var b = base()
        b.text = "later"
        b.touch(.text, at: t0 + 30)
        #expect(a.merged(with: b).text == "later")
        #expect(b.merged(with: a).text == "later")
    }

    @Test func dayAndOrderMoveTogether() {
        var a = base()
        a.day = sep17.adding(days: 1)
        a.order = 7
        a.touch(.placement, at: t0 + 10)
        var b = base()
        b.order = 3
        b.touch(.placement, at: t0 + 5)
        let merged = b.merged(with: a)
        #expect(merged.day == sep17.adding(days: 1))
        #expect(merged.order == 7)
    }

    @Test func deletionSurvivesAnEditElsewhere() {
        var deleted = base()
        deleted.deletedAt = t0 + 10
        deleted.touch(.deletion, at: t0 + 10)
        var edited = base()
        edited.text = "edited after"
        edited.touch(.text, at: t0 + 20)
        let merged = edited.merged(with: deleted)
        #expect(merged.isDeleted)
        #expect(merged.text == "edited after")
    }

    @Test func tiesResolveTheSameWayOnEveryDevice() {
        var a = base()
        a.text = "alpha"
        a.touch(.text, at: t0 + 10)
        var b = base()
        b.text = "beta"
        b.touch(.text, at: t0 + 10)
        #expect(a.merged(with: b) == b.merged(with: a))
    }

    @Test func sameContentAllowsForAMillisecondOfDrift() {
        var completed = base()
        completed.completedAt = t0 + 20
        completed.touch(.completion, at: t0 + 20)
        // As it comes back from the task file or CloudKit.
        var reloaded = completed
        reloaded.completedAt = t0 + 20.0004
        reloaded.fieldTimes.completion = t0 + 20.0004
        #expect(completed.hasSameContent(as: reloaded))
        #expect(completed.hasSameContent(as: completed))
    }

    @Test func sameContentSeesEveryKindOfChange() {
        let original = base()
        var text = original
        text.text = "edited"
        var moved = original
        moved.order = 2
        var completed = original
        completed.completedAt = t0 + 20
        var deleted = original
        deleted.deletedAt = t0 + 20
        // Same values, changed later: still a different version.
        var touched = original
        touched.touch(.text, at: t0 + 20)
        for changed in [text, moved, completed, deleted, touched] {
            #expect(!original.hasSameContent(as: changed))
        }
    }
}
