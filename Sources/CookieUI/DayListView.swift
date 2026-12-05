import SwiftUI
import CookieCore

/// The single entry field. Lives outside the day list so its draft survives
/// switching days, and always adds to the currently selected day.
public struct EntryBar: View {
    @Environment(TaskStore.self) private var store
    @Environment(DayNavigation.self) private var navigation
    @Binding var draft: String
    @FocusState private var focused: Bool
    let day: CalendarDay
    /// Bumped to put the cursor in the field, for windows (the menu bar
    /// panel) that become active after the field appears.
    var focusRequest = 0

    public init(draft: Binding<String>, day: CalendarDay, focusRequest: Int = 0) {
        _draft = draft
        self.day = day
        self.focusRequest = focusRequest
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(focused ? Color.cookieAccent : .secondary)
            TextField(placeholder, text: $draft)
                .textFieldStyle(.plain)
                .font(.body)
                .focused($focused)
                .onSubmit(submit)
                // Stops at the limit instead of cutting the task short later.
                .onChange(of: draft) { _, text in
                    if text.count > TaskText.maxLength { draft = TaskText.limited(text) }
                }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(focused ? 0.08 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.cookieAccent.opacity(focused ? 0.5 : 0), lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.15), value: focused)
        #if os(macOS)
        // Ready to type on launch. Not on the iPhone, where the keyboard
        // would cover half the screen before anything is asked of it.
        .onAppear { focused = true }
        #endif
        .onChange(of: focusRequest) { focused = true }
    }

    private var placeholder: String {
        let today = navigation.today
        if day == today { return "Add a task for today" }
        if day == today.adding(days: 1) { return "Add a task for tomorrow" }
        if day == today.adding(days: -1) { return "Add a task for yesterday" }
        // Counted in days, not seconds: a week with a clock change in it
        // is an hour short or long.
        let within = day > today.adding(days: -6) && day < today.adding(days: 6)
        let label = day.date().formatted(within ? .dateTime.weekday(.wide) : .dateTime.month(.abbreviated).day())
        return "Add a task for \(label)"
    }

    private func submit() {
        // Enter adds the task, clears the field, and keeps focus. The store
        // ignores whitespace-only input.
        #if os(iOS)
        // On the iPhone, Return on an empty field is the way out: it puts
        // the keyboard away.
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = ""
            focused = false
            return
        }
        #endif
        store.add(draft, to: day)
        draft = ""
        focused = true
    }
}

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
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.titleCapHeight / 2 }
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

struct TaskRow: View {
    @Environment(TaskStore.self) private var store
    @Environment(DayNavigation.self) private var navigation
    @Environment(DragController.self) private var drag
    @Environment(CompletionBatch.self) private var completions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager
    @Environment(\.isCurrentDayPage) private var isCurrentPage
    let task: TaskItem
    /// Shown for earlier-unfinished rows so their assigned day is visible.
    let showsDate: Bool
    let onDelete: (UUID) -> Void

    // Local animation state so the check, the strikethrough sweep, and the
    // removal can play in sequence before the store changes.
    @State private var checked: Bool
    @State private var strike: CGFloat
    @State private var completing = false
    /// Rolling cookie: true once it leaves the checkbox; progress 0...1
    /// along the row.
    @State private var rolling = false
    @State private var roll: CGFloat = 0
    /// Checkbox frame in the row's own space, for the wipe edge and the
    /// rolling cookie's path.
    @State private var checkFrame: CGRect = .zero
    @State private var hovering = false

    // Inline editing: the text swaps for a field holding a working copy,
    // committed on Enter or when focus leaves, discarded on Escape.
    @State private var editing = false
    @State private var editText = ""
    #if os(macOS)
    /// Set when editing starts, until the new field's select-all has been
    /// turned into a cursor at the end.
    @State private var placeCursorAtEnd = false
    #endif
    @FocusState private var editFocused: Bool

    private var rowSpace: String { "row-\(task.id.uuidString)" }

    // Drag bookkeeping: the row's frame in the window for the grab offset,
    // and whether this gesture already started a session (so a cancelled
    // drag doesn't restart while the button is still down). The frame is in
    // a plain box, not state: it changes on every frame while the list
    // slides (the calendar folding, say), and as state it re-rendered every
    // row on every frame.
    @State private var windowFrame = FrameBox()
    /// The row's width, for the completion roll. Changes only on resize.
    @State private var width: CGFloat = 0
    @State private var dragStarted = false

    private var isBeingDragged: Bool { drag.draggedTaskID == task.id }

    init(task: TaskItem, showsDate: Bool, onDelete: @escaping (UUID) -> Void) {
        self.task = task
        self.showsDate = showsDate
        self.onDelete = onDelete
        _checked = State(initialValue: task.isCompleted)
        _strike = State(initialValue: task.isCompleted ? 1 : 0)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            CheckCircle(checked: checked, cookieHidden: rolling, action: toggle)
                .accessibilityLabel(task.text)
                .accessibilityValue(checked ? "completed" : "not completed")
                .onGeometryChange(for: CGRect.self, of: { [rowSpace] in $0.frame(in: .named(rowSpace)) }) { checkFrame = $0 }

            Group {
                if editing {
                    editor
                } else {
                    label
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            // A tap on the text column edits, so the checkbox keeps its own
            // tap. Off while editing, so taps move the cursor as usual.
            .contentShape(Rectangle())
            .gesture(TapGesture().onEnded(beginEditing), including: editing ? .subviews : .all)
            #endif

            if showsDate {
                // Every Earlier row is past due; the red matches the
                // calendar's filled past-due dot.
                Text(task.day.date().formatted(.dateTime.month(.abbreviated).day()))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.overdue.opacity(0.9))
            }
        }
        .coordinateSpace(name: rowSpace)
        // While the cookie rolls, everything left of its center is wiped
        // away, ring included, so the row is blank once it leaves.
        .mask {
            // Padded so the cookie, which overhangs the ring, isn't trimmed.
            if rolling {
                WipeMask(progress: roll, startX: checkFrame.midX, rowWidth: width)
                    .padding(-4)
            } else {
                Rectangle()
                    .padding(-4)
            }
        }
        // The rolling cookie sits outside the mask, centered on the
        // checkbox's position (which is the first line of wrapped text) and
        // travels the row's full width so it rolls off the clipped edge.
        .overlay(alignment: .topLeading) {
            if rolling {
                CookieGlyph()
                    .frame(width: CheckCircle.cookieSize, height: CheckCircle.cookieSize)
                    .rotationEffect(.degrees(Double(roll) * 540))
                    .position(x: checkFrame.midX + roll * width, y: checkFrame.midY)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, Self.rowPadding)
        // Hover highlight, inset from the window edges. Off during drags and
        // the completion roll, where it would flicker under the pointer.
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(editing ? 0.07 : hovering && !drag.isDragging && !completing ? 0.05 : 0))
                .padding(.horizontal, 8)
        }
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
        }
        .clipped()
        .contentShape(Rectangle())
        #if os(macOS)
        // Double-clicking anywhere in the row edits it, not only on the
        // words. Off while editing, so a double-click in the field selects
        // a word as usual.
        .gesture(TapGesture(count: 2).onEnded(beginEditing), including: editing ? .none : .all)
        #endif
        .opacity(isBeingDragged ? 0.25 : 1)
        .reportFrame { windowFrame.rect = $0; if isCurrentPage { drag.rowFrames[task.id] = $0 } }
        // A row that has left the list (scrolled far off, or its section
        // folded) must not leave its last frame behind as a drop target.
        // Only its own frame: when the list changes days, the same task can
        // already be showing in the new list (under Earlier, say), whose
        // row has reported a frame of its own by the time this one goes.
        .onDisappear {
            if drag.rowFrames[task.id] == windowFrame.rect { drag.rowFrames[task.id] = nil }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        #if os(macOS)
        // No row drag while editing, so dragging selects text instead.
        .gesture(dragGesture, including: editing ? .subviews : .all)
        #else
        // Press and hold to lift the row, then drag; a hold without moving
        // opens the context menu instead.
        .onDrag {
            drag.beginTouch(task: task, rowFrame: windowFrame.rect)
            return NSItemProvider(object: task.id.uuidString as NSString)
        } preview: {
            // Invisible: the planner draws the dragged task itself, so it
            // can turn into a cookie over the calendar, which a system
            // preview can't do.
            Color.clear.frame(width: 1, height: 1)
        }
        #endif
        .contextMenu {
            Button("Edit", action: beginEditing)
            if showsDate {
                Button("Move to Today") { store.move(task.id, to: navigation.today) }
            }
            Menu("Move To") {
                ForEach(moveDays, id: \.self) { day in
                    Button(Self.moveLabel(for: day, today: navigation.today)) {
                        store.move(task.id, to: day)
                    }
                }
            }
            Button("Delete", role: .destructive) { onDelete(task.id) }
        }
        #if os(iOS)
        // Swiping to another day carries this row off screen; finish its
        // edit rather than leave it open there.
        .onChange(of: isCurrentPage) { _, current in if !current { commitEdit() } }
        #endif
    }

    /// Today and the next three days, minus the one the task is already on.
    private var moveDays: [CalendarDay] {
        (0...3).map { navigation.today.adding(days: $0) }.filter { $0 != task.day }
    }

    private static func moveLabel(for day: CalendarDay, today: CalendarDay) -> String {
        switch day {
        case today: "Today"
        case today.adding(days: 1): "Tomorrow"
        default: day.date().formatted(.dateTime.weekday(.wide))
        }
    }

    #if os(macOS)
    private var dragGesture: some Gesture {
        // Only starts the drag; the controller then follows the mouse on its
        // own, since this row can disappear mid-drag when the list changes.
        DragGesture(minimumDistance: 4, coordinateSpace: .named(windowSpace))
            .onChanged { value in
                if !dragStarted {
                    dragStarted = true
                    drag.begin(task: task, rowFrame: windowFrame.rect, grabbedAt: value.startLocation, now: value.location)
                }
            }
            .onEnded { _ in
                // Normally the controller has already ended the drag on
                // mouse-up; this is a no-op then.
                drag.end()
                dragStarted = false
            }
    }
    #endif

    /// Same font and wrapping as the label, so entering edit mode doesn't
    /// shift the row.
    private var editor: some View {
        TextField("Task", text: $editText, axis: .vertical)
            .textFieldStyle(.plain)
            .font(Self.rowFont)
            .focused($editFocused)
            .onSubmit(commitEdit)
            #if os(macOS)
            .onExitCommand(perform: cancelEdit)
            #else
            .submitLabel(.done)
            #endif
            .onChange(of: editText) { old, text in
                #if os(iOS)
                // The on-screen Return key adds a line break to a field
                // that wraps, rather than submitting. A task is one line,
                // so a typed line break saves the edit. A pasted block of
                // lines stays; its line breaks become spaces on saving.
                if TaskText.isTypedLineBreak(from: old, to: text) {
                    editText = old
                    commitEdit()
                    return
                }
                #endif
                if text.count > TaskText.maxLength { editText = TaskText.limited(text) }
            }
            .onChange(of: editFocused) { _, focused in
                // Clicking elsewhere commits, like renaming in Finder.
                if !focused { commitEdit() }
            }
            .onAppear {
                // Focus on the next turn: asked for in the same update that
                // adds the field, it doesn't take when another field (the
                // entry bar) already has the keyboard.
                DispatchQueue.main.async {
                    editFocused = true
                    #if os(macOS)
                    // Past focusing, leave the selection to the person.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { placeCursorAtEnd = false }
                    #endif
                }
            }
            #if os(macOS)
            // A newly focused field selects all its text. Turn that into a
            // cursor at the end as it happens, before it's drawn, so the
            // selection never flashes.
            .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
                guard placeCursorAtEnd, let editor = note.object as? NSTextView,
                      editor.string == editText else { return }
                let length = (editor.string as NSString).length
                guard editor.selectedRange() != NSRange(location: length, length: 0) else { return }
                placeCursorAtEnd = false
                editor.setSelectedRange(NSRange(location: length, length: 0))
            }
            #endif
    }

    private func beginEditing() {
        guard !editing, !completing else { return }
        editText = task.text
        #if os(macOS)
        placeCursorAtEnd = true
        #endif
        editing = true
    }

    /// Saves the edit. Text that normalizes to nothing reverts rather than
    /// deleting, since Delete has its own menu item.
    private func commitEdit() {
        guard editing else { return }
        editing = false
        let id = task.id
        let old = task.text
        guard let new = TaskText.normalized(editText), new != old else { return }
        TaskUndo.setText(id, to: new, from: old, in: store, undoManager: undoManager)
    }

    private func cancelEdit() {
        editing = false
    }

    /// Plain text with a struck copy masked from the leading edge, so the
    /// strikethrough sweeps left to right (and per line for wrapped text).
    private var label: some View {
        let base = Text(task.text)
            .font(Self.rowFont)
            .fixedSize(horizontal: false, vertical: true)
        return ZStack(alignment: .leading) {
            base.foregroundStyle(checked ? .secondary : .primary)
            base.strikethrough(true, color: .secondary)
                .foregroundStyle(.secondary)
                .mask(alignment: .leading) {
                    StrikeMask(progress: strike)
                }
        }
    }

    #if os(macOS)
    static let rowPadding: CGFloat = 7
    #else
    static let rowPadding: CGFloat = 11
    #endif

    /// Task text. A step up from body on the iPhone, where rows are read
    /// at arm's length; still scales with Dynamic Type.
    #if os(macOS)
    static let rowFont = Font.body
    #else
    static let rowFont = Font.title3
    #endif

    private func toggle() {
        guard !completing else { return }
        if task.isCompleted {
            // Unchecking is immediate: the row returns to its old position.
            store.setCompleted(task.id, false)
            return
        }
        completing = true
        if reduceMotion {
            checked = true
            strike = 1
            store.setCompleted(task.id, true)
            return
        }
        // 1. The circle fills with the cookie.
        withAnimation(.spring(duration: 0.18, bounce: 0.45)) { checked = true }
        // 2. The cookie rolls off to the right, sweeping the strikethrough
        //    behind it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            rolling = true
            withAnimation(.easeIn(duration: 0.6)) { roll = 1 }
        }
        // 3. The row clears, together with any others checked off in quick
        //    succession.
        completions.complete(task.id, in: store, after: 0.95)
    }
}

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

/// Mask for the struck copy of the text: a fraction of its width from the
/// leading edge. Animatable so the sweep is per-frame.
struct StrikeMask: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width * progress, height: rect.height))
    }
}

/// Mask for the whole row while the cookie rolls: only what lies right of
/// the cookie's center stays visible. Animatable so the edge follows the
/// cookie's interpolated position every frame.
struct WipeMask: Shape {
    var progress: CGFloat
    var startX: CGFloat
    var rowWidth: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let edge = startX + progress * rowWidth
        return Path(CGRect(x: edge, y: rect.minY, width: max(0, rect.maxX - edge), height: rect.height))
    }
}

struct CheckCircle: View {
    let checked: Bool
    /// True while the cookie is rolling away, so the circle shows empty.
    var cookieHidden = false
    let action: () -> Void

    #if os(macOS)
    static let ringSize: CGFloat = 18
    /// Larger than the ring so the cookie covers it completely.
    static let cookieSize: CGFloat = 22
    /// Lowers the ring's center from the first line's baseline to the
    /// middle of its lowercase letters.
    static let baselineOffset: CGFloat = 5
    #else
    static let ringSize: CGFloat = 22
    static let cookieSize: CGFloat = 27
    static let baselineOffset: CGFloat = 7
    #endif
    /// Hit area beyond the ring: a fingertip needs far more than a pointer.
    #if os(macOS)
    static let touchSlop: CGFloat = 2
    #else
    static let touchSlop: CGFloat = 12
    #endif

    @State private var hovering = false
    /// True while the pointer is down. Gesture state, so SwiftUI resets it
    /// even when the press is cancelled (say, by a scroll) rather than
    /// ended; a plain flag cleared in onEnded could stick and swallow every
    /// later click.
    @GestureState private var pointerDown = false
    /// Whether this press has already fired, so it fires once.
    @State private var fired = false

    var body: some View {
        #if os(macOS)
        // Fires on mouse-down rather than release, so the cookie lands the
        // instant the click does.
        content
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pointerDown) { _, down, _ in down = true }
                .onChanged { _ in
                    guard !fired else { return }
                    fired = true
                    action()
                }
                .onEnded { _ in fired = false })
            // A cancelled press never reaches onEnded; the reset of the
            // gesture state catches it instead.
            .onChange(of: pointerDown) { _, down in
                if !down { fired = false }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
            .padding(-Self.touchSlop)
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.baselineOffset }
        #else
        // A plain button on touch, where firing on touch-down would also
        // fire when a scroll starts on the checkbox.
        Button(action: action) { content }
            .buttonStyle(CheckPressStyle())
            // A light tap as the cookie lands, so the check registers in
            // the hand as well as on screen.
            .sensoryFeedback(.impact(weight: .light), trigger: checked) { _, now in now }
            .padding(-Self.touchSlop)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.baselineOffset }
        #endif
    }

    private var content: some View {
        ZStack {
            // Warms to the accent on hover to show it is the click target.
            Circle()
                .strokeBorder(
                    hovering && !checked ? Color.cookieAccent : Color.secondary.opacity(0.6),
                    lineWidth: 1.5
                )
                .frame(width: Self.ringSize, height: Self.ringSize)
            // Inserted at full strength and only scaled in, so the cookie
            // is solid on the first frame; fading it in read as lag.
            if checked && !cookieHidden {
                CookieGlyph()
                    .frame(width: Self.cookieSize, height: Self.cookieSize)
                    .transition(.scale(scale: 0.7))
            }
        }
        .frame(width: Self.ringSize, height: Self.ringSize)
        // The extra hit area around the ring doesn't take up layout
        // space; the caller pads it back by -touchSlop.
        .padding(Self.touchSlop)
        .contentShape(Rectangle())
    }
}

#if os(iOS)
/// Shows the press the moment the finger lands: the ring warms to the
/// accent and dips slightly. The action itself waits for the lift, so a
/// scroll that starts on the checkbox doesn't complete the task.
private struct CheckPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                Circle()
                    .strokeBorder(Color.cookieAccent, lineWidth: 1.5)
                    .frame(width: CheckCircle.ringSize, height: CheckCircle.ringSize)
                    .opacity(configuration.isPressed ? 1 : 0)
            }
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
#endif

/// The app's cookie. On the Mac, drawn from the bundled SVG (the same source
/// as the Dock icon), with the Dock icon as a fallback when running outside
/// the bundle; on the iPhone, the "Cookie" image in the app's asset catalog,
/// rendered from the same SVG.
struct CookieGlyph: View {
    /// Decodes the cookie ahead of its first use, which otherwise lands in
    /// the first frame of the first drag.
    static func preload() {
        #if os(macOS)
        _ = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        _ = UIImage(named: "Cookie")?.preparingForDisplay()
        #endif
    }

    #if os(macOS)
    private static let image: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "svg"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp.applicationIconImage
    }()
    #endif

    var body: some View {
        #if os(macOS)
        if let image = Self.image {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        } else {
            Circle().fill(.orange)
        }
        #else
        Image("Cookie")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
        #endif
    }
}
