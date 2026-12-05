import SwiftUI
import CookieCore

/// The rows a day's list shows, compared to decide when to animate it.
private struct ShownRows: Equatable {
    var active: [TaskItem]
    var completed: [TaskItem]
    var earlier: [TaskItem]
}

public struct DayListView: View {
    @Environment(TaskStore.self) private var store
    @Environment(DayNavigation.self) private var navigation
    @Environment(DragController.self) private var drag
    @Environment(CompletionBatch.self) private var completions
    @Environment(\.undoManager) private var undoManager
    @Environment(\.isCurrentDayPage) private var isCurrentPage
    // Animated @State mirrors of the persisted section states; see
    // CalendarView for why @AppStorage cannot be animated directly.
    @AppStorage("completedExpanded") private var storedCompletedExpanded = false
    @AppStorage("earlierExpanded") private var storedEarlierExpanded = true
    @State private var completedExpanded = false
    @State private var earlierExpanded = true
    /// True once rows have scrolled under the pinned day header.
    @State private var scrolled = false

    let day: CalendarDay
    /// Off in the menu bar panel, which shows the date in its own header.
    var showsHeader = true

    public init(day: CalendarDay, showsHeader: Bool = true) {
        self.day = day
        self.showsHeader = showsHeader
    }

    private var isToday: Bool { day == navigation.today }

    public var body: some View {
        let active = store.activeTasks(on: day)
        let completed = store.completedTasks(on: day)
        let earlier = isToday ? store.earlierUnfinished(before: day) : []

        ScrollView {
            // The day header is pinned so the list never loses its date; a
            // hairline under it appears once rows scroll beneath.
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                Section {
                    if !earlier.isEmpty {
                        SectionHeader(title: "Earlier", count: earlier.count, expanded: $earlierExpanded)
                            .reportFrame { if isCurrentPage { drag.earlierHeaderFrame = $0 } }
                        if earlierExpanded {
                            ForEach(earlier) { task in
                                TaskRow(task: task, showsDate: true, onDelete: delete)
                                    .transition(rowTransition)
                            }
                        }
                        SectionHeader(title: "Today", count: active.count)
                            .padding(.top, 4)
                    }

                    // Plain VStack so the container has a frame even when empty,
                    // which anchors the drag insertion line on an empty day.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(active) { task in
                            TaskRow(task: task, showsDate: false, onDelete: delete)
                                .transition(rowTransition)
                        }
                    }
                    .reportFrame { if isCurrentPage { drag.activeListFrame = $0 } }
                    .onChange(of: active.map(\.id), initial: true) { _, ids in
                        if isCurrentPage { drag.activeRows = ids }
                    }
                    .onChange(of: isCurrentPage) { _, current in
                        if current { drag.activeRows = active.map(\.id) }
                    }

                    if active.isEmpty && earlier.isEmpty {
                        Text(completed.isEmpty ? "Nothing planned" : "All done")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }

                    if !completed.isEmpty {
                        completedSection(completed)
                    }
                } header: {
                    if showsHeader { dayHeader }
                }
            }
            // Extra room so the last row clears the window's rounded corner.
            .padding(.bottom, 28)
            // Keyed to this day's rows, not every task: a change elsewhere
            // (a sync, another day) neither animates this list nor makes
            // SwiftUI compare the whole task list on every render.
            .animation(.snappy(duration: 0.3), value: ShownRows(active: active, completed: completed, earlier: earlier))
        }
        #if os(iOS)
        // Dragging the list down tucks the keyboard away with the finger.
        .scrollDismissesKeyboard(.interactively)
        #endif
        .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y > 0.5 }) { _, isScrolled in
            scrolled = isScrolled
        }
        .reportFrame { if isCurrentPage { drag.listFrame = $0 } }
        // The rows showing under Earlier, so a drag knows when one of them
        // is released over its own section.
        .onChange(of: earlierExpanded ? earlier.map(\.id) : [], initial: true) { _, ids in
            if isCurrentPage { drag.earlierRows = ids }
        }
        .onChange(of: isCurrentPage) { _, current in
            if current { drag.earlierRows = earlierExpanded ? earlier.map(\.id) : [] }
        }
        .onAppear {
            completedExpanded = storedCompletedExpanded
            earlierExpanded = storedEarlierExpanded
        }
        .onChange(of: completedExpanded) { _, value in storedCompletedExpanded = value }
        .onChange(of: earlierExpanded) { _, value in storedEarlierExpanded = value }
        // Neighboring day pages stay alive on the iPhone; follow a toggle
        // made on another page.
        .onChange(of: storedCompletedExpanded) { _, value in completedExpanded = value }
        .onChange(of: storedEarlierExpanded) { _, value in earlierExpanded = value }
        // A row checked just before the list changes days is still rolling;
        // complete it now rather than show it unchecked again.
        .onDisappear { completions.flushNow() }
        .onChange(of: isCurrentPage) { _, current in if !current { completions.flushNow() } }
    }

    private var dayHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(day.date().formatted(.dateTime.weekday(.wide)))
                .font(.title3.weight(.semibold))
            Text(day.date().formatted(.dateTime.month(.wide).day()))
                .font(.title3)
                .foregroundStyle(.secondary)
            if isToday {
                Text("Today")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.cookieAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.cookieAccent.opacity(0.14)))
                    // Centered on the title's capitals rather than sharing
                    // its baseline, where the pill's padding hung below the
                    // line and it sat low.
                    .alignmentGuide(.firstTextBaseline) { [capHeight = Self.titleCapHeight] in
                        $0[VerticalAlignment.center] + capHeight / 2
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
        .background(.background)
        .overlay(alignment: .bottom) {
            Divider().opacity(scrolled ? 1 : 0)
        }
        .animation(.easeOut(duration: 0.15), value: scrolled)
    }

    /// Cap height of the day title's font, at the current text size.
    private static var titleCapHeight: CGFloat {
        #if os(macOS)
        NSFont.preferredFont(forTextStyle: .title3).capHeight
        #else
        UIFont.preferredFont(forTextStyle: .title3).capHeight
        #endif
    }

    private func completedSection(_ completed: [TaskItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "Completed", count: completed.count, expanded: $completedExpanded)

            if completedExpanded {
                ForEach(completed) { task in
                    TaskRow(task: task, showsDate: false, onDelete: delete)
                        .transition(rowTransition)
                }
            }
        }
        .padding(.top, 6)
    }

    private var rowTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: -4)),
            removal: .opacity
        )
    }

    private func delete(_ id: UUID) {
        TaskUndo.delete(id, in: store, undoManager: undoManager)
    }
}

/// Changes that Edit > Undo can take back. Each registers its own inverse,
/// which registers this change again, so Redo works too.
@MainActor
enum TaskUndo {
    static func delete(_ id: UUID, in store: TaskStore, undoManager: UndoManager?) {
        store.delete(id)
        undoManager?.registerUndo(withTarget: store) { [weak undoManager] store in
            MainActor.assumeIsolated { restore(id, in: store, undoManager: undoManager) }
        }
        undoManager?.setActionName("Delete Task")
    }

    static func restore(_ id: UUID, in store: TaskStore, undoManager: UndoManager?) {
        store.restore(id)
        undoManager?.registerUndo(withTarget: store) { [weak undoManager] store in
            MainActor.assumeIsolated { delete(id, in: store, undoManager: undoManager) }
        }
        undoManager?.setActionName("Delete Task")
    }

    static func setText(_ id: UUID, to text: String, from old: String, in store: TaskStore, undoManager: UndoManager?) {
        store.updateText(id, text)
        undoManager?.registerUndo(withTarget: store) { [weak undoManager] store in
            MainActor.assumeIsolated { setText(id, to: old, from: text, in: store, undoManager: undoManager) }
        }
        undoManager?.setActionName("Edit Task")
    }
}

/// A frame kept outside SwiftUI's change tracking: writing it doesn't
/// re-render the view that holds it.
final class FrameBox {
    var rect: CGRect = .zero
}

extension EnvironmentValues {
    /// False on the iPhone's day pages beside the one showing. They mustn't
    /// feed the drag their frames, which would point drops at a page that
    /// is off screen.
    @Entry var isCurrentDayPage = true
}

/// Section header: a left-aligned "Title  N". With an `expanded` binding it
/// is a collapse toggle with a chevron that turns like the month title's;
/// without one it is a plain label.
struct SectionHeader: View {
    let title: String
    let count: Int
    var expanded: Binding<Bool>? = nil

    var body: some View {
        if let expanded {
            Button {
                withAnimation(.snappy(duration: 0.25)) { expanded.wrappedValue.toggle() }
            } label: {
                label(chevronOpen: expanded.wrappedValue)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(count)")
            .accessibilityValue(expanded.wrappedValue ? "expanded" : "collapsed")
        } else {
            label(chevronOpen: nil)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title), \(count)")
        }
    }

    private func label(chevronOpen: Bool?) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            if let chevronOpen {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(chevronOpen ? 0 : -90))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }
}
