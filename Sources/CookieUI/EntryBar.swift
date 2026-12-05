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
