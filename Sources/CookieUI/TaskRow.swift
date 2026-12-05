import SwiftUI
import CookieCore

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

    // Local animation state so the check, the roll, and the removal can
    // play in sequence before the store changes.
    @State private var checked: Bool
    /// Struck through: completed, or checked with Reduce Motion on, where
    /// there is no roll to wait for.
    @State private var struck: Bool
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
        _struck = State(initialValue: task.isCompleted)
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

    /// The task's text, struck through once completed. One text, so
    /// VoiceOver reads it once.
    private var label: some View {
        Text(task.text)
            .font(Self.rowFont)
            .strikethrough(struck, color: .secondary)
            .foregroundStyle(checked ? .secondary : .primary)
            .fixedSize(horizontal: false, vertical: true)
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
            struck = true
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
