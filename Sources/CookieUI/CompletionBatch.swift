import SwiftUI
import CookieCore

/// Holds completed rows in place while several are checked off in a row,
/// then clears them together. Clearing each one as its own roll finished
/// moved the rows below mid-tap, so the next check could miss or land on
/// the wrong task.
///
/// One per window, so closing the menu bar panel or changing days in one
/// window never clears rows still rolling in the other.
@MainActor
@Observable
public final class CompletionBatch {
    /// Each task with the moment it was checked, so the Completed section
    /// keeps the order they were checked off in.
    @ObservationIgnored private var pending: [(id: UUID, at: Date)] = []
    @ObservationIgnored private var flush: DispatchWorkItem?
    @ObservationIgnored private weak var store: TaskStore?

    /// Every batch alive, so all of them can be completed at quit.
    private static let all = NSHashTable<CompletionBatch>.weakObjects()

    public init() {
        Self.all.add(self)
    }

    /// Marks `id` completed once `delay` has passed with no further check
    /// in this window; each new check restarts the wait for the whole batch.
    func complete(_ id: UUID, in store: TaskStore, after delay: TimeInterval) {
        self.store = store
        pending.append((id, .now))
        flush?.cancel()
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.3)) { self?.commit() }
        }
        flush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Completes whatever is still waiting, without the wait. Until then a
    /// check lives only here, so this runs when the rows that were rolling
    /// leave the screen.
    func flushNow() {
        flush?.cancel()
        commit()
    }

    /// Completes what every window still holds: before the tasks are saved
    /// at quit or on the way to the background.
    static func flushAll() {
        for batch in all.allObjects { batch.flushNow() }
    }

    private func commit() {
        let batch = pending
        pending = []
        flush = nil
        guard let store else { return }
        for item in batch {
            // Deleted, or completed from the other window, while it rolled.
            guard store.task(item.id)?.isActive == true else { continue }
            store.setCompleted(item.id, true, at: item.at)
        }
    }
}
