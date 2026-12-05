import SwiftUI
import CookieCore
#if os(macOS)
import AppKit
#endif

/// Where a dragged task would land if released now.
enum DropTarget: Equatable {
    case calendar(CalendarDay)
    case list(CalendarDay, index: Int)
    case none
}

/// In-window drag of a task row. Views report their frames (in the "window"
/// coordinate space) here; the row's gesture feeds pointer locations; the
/// overlay reads the ghost position and insertion line.
///
/// This is a custom gesture rather than system drag-and-drop because the
/// list under the pointer has to change days while the drag continues:
/// resting on a calendar day shows that day's list, ready for the drop.
@MainActor
@Observable
public final class DragController {
    struct Session {
        let taskID: UUID
        let text: String
        let isCompleted: Bool
        let sourceDay: CalendarDay
        /// Pointer offset from the row's top-left at grab time, so the ghost
        /// stays under the pointer where it was picked up.
        var grabOffset: CGSize
        var width: CGFloat
        var location: CGPoint
        /// Fixed left edge for the card, when it should only follow the
        /// pointer up and down: touch rows span the screen, so sliding
        /// sideways would just push the card off the edge.
        var cardX: CGFloat? = nil
        /// How far the cookie has rolled, in points of travel: right and
        /// down add, left and up take away.
        var roll: CGFloat = 0
    }

    static let cellDwell: TimeInterval = 0.35
    static let arrowDwell: TimeInterval = 0.5

    private(set) var session: Session? {
        didSet {
            // Kept apart from the session, whose location changes on every
            // pointer move: rows only need to know which one is lifted.
            if session?.taskID != draggedTaskID { draggedTaskID = session?.taskID }
        }
    }
    /// The task being dragged, if any.
    private(set) var draggedTaskID: UUID?

    // Geometry reported by views, in the "window" coordinate space.
    var cellFrames: [CalendarDay: CGRect] = [:]
    var rowFrames: [UUID: CGRect] = [:]
    /// Active rows of the selected day, in list order.
    var activeRows: [UUID] = []
    /// Rows showing in the Earlier section, and its header. The rows are
    /// empty when the section isn't showing; the header's frame is only
    /// meaningful while there are rows.
    var earlierRows: [UUID] = []
    var earlierHeaderFrame: CGRect = .zero
    var activeListFrame: CGRect = .zero
    var listFrame: CGRect = .zero
    var previousMonthFrame: CGRect = .zero
    var nextMonthFrame: CGRect = .zero
    /// The whole calendar, where the dragged card turns into a cookie.
    var calendarFrame: CGRect = .zero
    /// Whether resting on the arrows steps days rather than months. The
    /// menu bar panel has no calendar, so its arrows always step days.
    public var arrowsStepDays = false
    /// Whether the calendar is folded away, set by the calendar view: no
    /// day cells are targets then, and the arrows step days.
    @ObservationIgnored var calendarCollapsed = false
    /// The 42 days the calendar shows, as it laid them out, so hit testing
    /// matches what is on screen without working the grid out again.
    @ObservationIgnored private var liveGrid: (month: CalendarMonth, days: [CalendarDay])?

    // Hover state.
    private(set) var hoverKey: AnyHashable?

    @ObservationIgnored private var dwellTimer: Timer?
    #if os(macOS)
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var mouseMonitor: Any?
    @ObservationIgnored private var resignObserver: (any NSObjectProtocol)?
    /// The window the drag began in. Positions are in its coordinates, so
    /// events from any other window (the menu bar panel beside the main
    /// window, say) can't be placed.
    @ObservationIgnored private weak var dragWindow: NSWindow?
    #else
    /// A touch drag the system has lifted but the finger hasn't moved yet,
    /// with where the finger was first reported. It becomes the session
    /// once the finger travels, so a long press that only opens the context
    /// menu (and never drops anything, so never ends) leaves no dimmed row.
    @ObservationIgnored private var pendingTouch: Session?
    @ObservationIgnored private var pendingOrigin: CGPoint?
    @ObservationIgnored private var pendingRowFrame: CGRect = .zero
    #endif

    private let navigation: DayNavigation
    private let store: TaskStore

    public init(navigation: DayNavigation, store: TaskStore) {
        self.navigation = navigation
        self.store = store
    }

    public var isDragging: Bool { draggedTaskID != nil }

    /// Whether the drag is over the calendar, where it's carried as a
    /// cookie rather than a card.
    var isOverCalendar: Bool {
        guard let session else { return false }
        return calendarFrame.contains(session.location)
    }

    // MARK: Session

    #if os(macOS)
    /// Starts a drag from a row's gesture. From here on the drag follows the
    /// mouse itself rather than the row's gesture: resting on a calendar day
    /// swaps the list, which removes the row (and its gesture) mid-drag.
    func begin(task: TaskItem, rowFrame: CGRect, grabbedAt start: CGPoint, now location: CGPoint) {
        guard session == nil else { return }
        session = Session(
            taskID: task.id,
            text: task.text,
            isCompleted: task.isCompleted,
            sourceDay: task.day,
            grabOffset: CGSize(width: start.x - rowFrame.minX, height: start.y - rowFrame.minY),
            width: rowFrame.width,
            location: location
        )
        updateHover(at: location)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event } // Escape
            MainActor.assumeIsolated { self?.cancel() }
            return nil
        }
        dragWindow = NSApp.currentEvent?.window
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let location = self.windowLocation(of: event) else {
                    // Let go somewhere that can't be placed. The row that
                    // started the drag may be gone by now, so nothing else
                    // would end it; dropping at the last known position
                    // could move the task where it was never released.
                    if event.type == .leftMouseUp { self.cancel() }
                    return
                }
                self.update(location: location)
                if event.type == .leftMouseUp { self.end() }
            }
            return event
        }
        // Switching apps mid-drag sends the release elsewhere, which would
        // leave the dragged card on screen with nothing to end it.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    /// The event's position in the "window" coordinate space: points from
    /// the window's top-left, since the content runs under the title bar.
    /// Nil for an event outside the window the drag began in.
    private func windowLocation(of event: NSEvent) -> CGPoint? {
        guard let window = event.window else { return nil }
        if dragWindow == nil { dragWindow = window }
        guard window === dragWindow else { return nil }
        let point = event.locationInWindow
        return CGPoint(x: point.x, y: window.frame.height - point.y)
    }
    #else
    /// Readies a touch drag, when the system lifts a row. Positions then
    /// arrive from `TaskDropDelegate`, and the drag starts once they move.
    func beginTouch(task: TaskItem, rowFrame: CGRect) {
        // The system asks for the dragged item again during the drag (the
        // log showed several requests per drag). Those must leave the drag
        // alone: resetting here cancelled the dwell that switches days, so
        // a task could never reach another day.
        if session?.taskID == task.id || pendingTouch?.taskID == task.id { return }
        // A drag the system cut short (an incoming call, say) never
        // reported its end; clear it.
        reset()
        pendingTouch = Session(
            taskID: task.id,
            text: task.text,
            isCompleted: task.isCompleted,
            sourceDay: task.day,
            grabOffset: .zero,
            width: rowFrame.width,
            location: .zero,
            cardX: rowFrame.minX
        )
        pendingRowFrame = rowFrame
    }

    /// Whether a lifted row is waiting for the finger to move.
    var hasPendingTouch: Bool { pendingTouch != nil }

    /// Feeds a touch position; starts the pending drag once the finger has
    /// moved past a small slop.
    func updateTouch(location: CGPoint) {
        if session == nil, var pending = pendingTouch {
            guard let origin = pendingOrigin else {
                pendingOrigin = location
                return
            }
            guard hypot(location.x - origin.x, location.y - origin.y) > 6 else { return }
            // Hold the card centered on the finger vertically. The first
            // position arrives only once the drag is under way, often far
            // from the row (even over the calendar), so it can't give the
            // true grab point.
            pending.grabOffset = CGSize(width: 0, height: pendingRowFrame.height / 2)
            session = pending
            pendingTouch = nil
            pendingOrigin = nil
        }
        update(location: location)
    }
    #endif

    func update(location: CGPoint) {
        guard let old = session?.location else { return }
        // A touch session starts at .zero before its first position.
        if old != .zero {
            let dx = location.x - old.x, dy = location.y - old.y
            session?.roll += abs(dx) >= abs(dy) ? dx : dy
        }
        session?.location = location
        updateHover(at: location)
    }

    func end() {
        defer { reset() }
        guard let session else { return }
        switch target {
        case .calendar(let day):
            store.move(session.taskID, to: day)
            withAnimation(.snappy(duration: 0.3)) { navigation.select(day) }
        case .list(let day, let index):
            if session.isCompleted {
                // Completed tasks keep their state; position is by completion time.
                store.move(session.taskID, to: day)
            } else {
                store.move(session.taskID, to: day, at: index)
            }
        case .none:
            break
        }
    }

    func cancel() {
        reset()
    }

    // MARK: Targets

    var target: DropTarget {
        guard let session else { return .none }
        let p = session.location
        if let day = hitCell(at: p) { return .calendar(day) }
        if listFrame.contains(p) {
            // An Earlier row let go over its own section stays on its day.
            // Only a drop into today's list reassigns it, so picking a row
            // up and putting it back down changes nothing.
            if isOverEarlierSection(p), earlierRows.contains(session.taskID) { return .none }
            return .list(navigation.selectedDay, index: insertionIndex(at: p))
        }
        return .none
    }

    private func isOverEarlierSection(_ p: CGPoint) -> Bool {
        earlierHeaderFrame.contains(p) || earlierRows.contains { rowFrames[$0]?.contains(p) == true }
    }

    /// Y of the insertion line, or nil when there is nothing to show.
    var insertionY: CGFloat? {
        guard let session, !session.isCompleted, case .list(_, let index) = target else { return nil }
        let frames = orderedRowFrames(excluding: session.taskID)
        if frames.isEmpty { return activeListFrame.minY }
        return index < frames.count ? frames[index].minY : frames[frames.count - 1].maxY
    }

    private func hitCell(at p: CGPoint) -> CalendarDay? {
        // No targets while the calendar is folded away.
        guard !calendarCollapsed else { return nil }
        return visibleDays.first { cellFrames[$0]?.contains(p) == true }
    }

    /// The calendar day under `p`, if any. Internal for tests.
    func calendarDay(at p: CGPoint) -> CalendarDay? { hitCell(at: p) }

    private var visibleDays: [CalendarDay] {
        let month = navigation.displayedMonth
        if let liveGrid, liveGrid.month == month { return liveGrid.days }
        // A new month whose grid hasn't been shown yet.
        return month.gridDays()
    }

    /// Called by the calendar when it shows a month's grid (a new month, or
    /// the same month laid out from another first weekday). Frames of days
    /// no longer shown are dropped, so they stop being targets and don't
    /// pile up month after month.
    func showGrid(_ days: [CalendarDay], of month: CalendarMonth) {
        liveGrid = (month, days)
        let shown = Set(days)
        cellFrames = cellFrames.filter { shown.contains($0.key) }
    }

    /// A calendar cell's frame. Only the displayed month's grid reports:
    /// an outgoing month's cells keep reporting while they slide away, and
    /// would put the days it shares with the new month (its trailing and
    /// leading days) where they no longer are.
    func reportCell(_ day: CalendarDay, of month: CalendarMonth, frame: CGRect) {
        guard month == navigation.displayedMonth else { return }
        cellFrames[day] = frame
    }

    private func orderedRowFrames(excluding id: UUID) -> [CGRect] {
        activeRows.filter { $0 != id }.compactMap { rowFrames[$0] }
    }

    /// Index among the destination day's active rows (excluding the dragged
    /// task), matching `TaskStore.move(_:to:at:)`.
    private func insertionIndex(at p: CGPoint) -> Int {
        let frames = orderedRowFrames(excluding: session?.taskID ?? UUID())
        for (i, frame) in frames.enumerated() where p.y < frame.midY { return i }
        return frames.count
    }

    // MARK: Hover and dwell

    private func updateHover(at p: CGPoint) {
        // Calendar cells and month arrows share one dwell timer: a target
        // fires only if the pointer stays on it for the whole delay, so
        // crossing cells on the way to the list changes nothing.
        let key: AnyHashable?
        let delay: TimeInterval
        let action: () -> Void
        if let day = hitCell(at: p) {
            key = day
            delay = Self.cellDwell
            action = { [navigation] in
                withAnimation(.snappy(duration: 0.3)) { navigation.select(day) }
            }
        } else if previousMonthFrame.contains(p) {
            key = "previousMonth"
            delay = Self.arrowDwell
            action = { [weak self] in
                withAnimation(.snappy(duration: 0.3)) { self?.stepArrow(by: -1) }
            }
        } else if nextMonthFrame.contains(p) {
            key = "nextMonth"
            delay = Self.arrowDwell
            action = { [weak self] in
                withAnimation(.snappy(duration: 0.3)) { self?.stepArrow(by: 1) }
            }
        } else {
            key = nil
            delay = 0
            action = {}
        }
        if key != hoverKey {
            hoverKey = key
            dwellTimer?.invalidate()
            dwellTimer = nil
            if key != nil {
                dwellTimer = schedule(after: delay, repeats: false) { action() }
            }
        }
    }

    /// Mirrors the header arrows: months while the grid is shown, days when
    /// the calendar is collapsed or there is none.
    private func stepArrow(by amount: Int) {
        if arrowsStepDays || calendarCollapsed {
            navigation.select(navigation.selectedDay.adding(days: amount))
        } else {
            navigation.showMonth(navigation.displayedMonth.adding(months: amount))
        }
    }

    private func schedule(after interval: TimeInterval, repeats: Bool, _ block: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            MainActor.assumeIsolated { block() }
        }
        // Common modes so the timer fires while the mouse button is held.
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func reset() {
        dwellTimer?.invalidate()
        dwellTimer = nil
        #if os(macOS)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        keyMonitor = nil
        mouseMonitor = nil
        resignObserver = nil
        dragWindow = nil
        #else
        pendingTouch = nil
        pendingOrigin = nil
        #endif
        session = nil
        hoverKey = nil
    }
}

/// Ghost row and insertion line, drawn over the whole
/// window in its coordinate space. Never intercepts the pointer.
public struct DragOverlay: View {
    let drag: DragController

    public init(drag: DragController) {
        self.drag = drag
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            if let session = drag.session {
                if let y = drag.insertionY {
                    Rectangle()
                        .fill(Color.cookieAccent)
                        .frame(width: drag.listFrame.width - 32, height: 2)
                        .offset(x: drag.listFrame.minX + 16, y: y - 1)
                        .transition(.opacity)
                }
                ghost(session)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// The dragged task: a card over the list that folds into a big
    /// cookie over the calendar, and back again on the way down.
    private func ghost(_ session: DragController.Session) -> some View {
        let overCalendar = drag.isOverCalendar
        let width = max(session.width, 1)
        let cardX = session.cardX ?? session.location.x - session.grabOffset.width
        // Shrink toward the pointer.
        let anchor = UnitPoint(
            x: min(max((session.location.x - cardX) / width, 0), 1),
            y: session.grabOffset.height / max(Self.cardHeight, 1)
        )
        return ZStack(alignment: .topLeading) {
            DragCard(text: session.text, isCompleted: session.isCompleted, width: session.width)
                .scaleEffect(overCalendar ? 0.15 : 1, anchor: anchor)
                .opacity(overCalendar ? 0 : 1)
                .offset(x: cardX, y: session.location.y - session.grabOffset.height)
            CookieGlyph()
                .frame(width: Self.cookieSize, height: Self.cookieSize)
                // Rolls as it travels, sideways or up and down.
                .rotationEffect(.degrees(Double(session.roll) * 1.2))
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                .scaleEffect(overCalendar ? 1 : 0.2)
                .opacity(overCalendar ? 1 : 0)
                .position(session.location)
        }
        .animation(.spring(duration: 0.32, bounce: 0.35), value: overCalendar)
    }

    #if os(macOS)
    private static let cookieSize: CGFloat = 52
    private static let cardHeight: CGFloat = 32
    #else
    private static let cookieSize: CGFloat = 64
    private static let cardHeight: CGFloat = 48
    #endif
}

/// A task as it looks while being dragged: the row's checkbox ring and
/// text on a lightly tinted card, so it reads as one rectangle picked up
/// off the list. Drawn by the planner's drag overlay on both platforms.
struct DragCard: View {
    let text: String
    let isCompleted: Bool
    let width: CGFloat

    private static let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    #if os(macOS)
    private static let base = Color(nsColor: .windowBackgroundColor)
    #else
    private static let base = Color(uiColor: .systemBackground)
    #endif

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1.5)
                .frame(width: CheckCircle.ringSize, height: CheckCircle.ringSize)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + CheckCircle.baselineOffset }
            Text(text)
                .font(TaskRow.rowFont)
                .strikethrough(isCompleted)
                .foregroundStyle(isCompleted ? .secondary : .primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, TaskRow.rowPadding)
        .frame(width: width)
        .background {
            // Opaque base so the list doesn't show through, then the same
            // tint as a hovered row, a shade stronger.
            Self.shape.fill(Self.base)
                .overlay(Self.shape.fill(Color.primary.opacity(0.07)))
                .overlay(Self.shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        }
    }
}

#if os(iOS)
/// Feeds a touch drag's position to the drag controller. Attached to the
/// whole planner, so the finger's location is already in the shared
/// coordinate space, and every release lands here (the planner fills the
/// screen), which is what ends the session.
struct TaskDropDelegate: DropDelegate {
    let drag: DragController

    func validateDrop(info: DropInfo) -> Bool {
        drag.isDragging || drag.hasPendingTouch
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        drag.updateTouch(location: info.location)
        // Always accept, even over places that aren't targets, so the
        // release always arrives in `performDrop` and ends the session.
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        drag.updateTouch(location: info.location)
        let moved = drag.target != .none
        drag.end()
        return moved
    }

    func dropExited(info: DropInfo) {
        drag.cancel()
    }
}
#endif
