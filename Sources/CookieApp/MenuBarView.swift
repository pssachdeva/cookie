import SwiftUI
import AppKit
import CookieCore
import CookieUI

/// The menu bar panel: a day's tasks, with the Earlier and Completed
/// sections and an entry field. It opens on today and can step a day at a
/// time, whatever the main window is showing.
struct MenuBarView: View {
    @State private var navigation: DayNavigation
    @State private var drag: DragController
    @State private var completions = CompletionBatch()
    @State private var draft = ""
    @State private var panel: NSWindow?
    @State private var panelVisible = false
    @State private var focusRequest = 0
    @Environment(\.openWindow) private var openWindow

    init(store: TaskStore) {
        // Its own navigation, so it tracks today (midnight included) and
        // steps between days on its own, never following the main window's
        // selection.
        let navigation = DayNavigation()
        _navigation = State(initialValue: navigation)
        let drag = DragController(navigation: navigation, store: store)
        drag.arrowsStepDays = true
        _drag = State(initialValue: drag)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            SaveProblemBanner(insets: EdgeInsets(top: 0, leading: 12, bottom: 6, trailing: 12))

            EntryBar(draft: $draft, day: navigation.selectedDay, focusRequest: focusRequest)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)

            DayListView(day: navigation.selectedDay, showsHeader: false)
                .id(navigation.selectedDay)
        }
        .frame(width: 320, height: 440)
        .overlay { DragOverlay(drag: drag) }
        .animation(.easeOut(duration: 0.15), value: drag.isDragging)
        .coordinateSpace(name: windowSpace)
        .environment(navigation)
        .environment(drag)
        .environment(completions)
        .background(WindowReader { panel = $0 })
        .onExitCommand { dismissPanel() }
        // The panel stays alive between openings and doesn't take the
        // keyboard on its own, so each time it comes on screen make it the
        // key window and put the cursor in the entry field.
        // Only on the change from hidden to shown: occlusion changes also
        // arrive while the panel is open, and refocusing the entry field
        // then would cancel an edit in progress.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let panel, note.object as? NSWindow === panel else { return }
            let visible = panel.occlusionState.contains(.visible)
            defer { panelVisible = visible }
            guard visible, !panelVisible else { return }
            // Each opening starts back on today.
            navigation.goToToday()
            NSApp.activate()
            panel.makeKey()
            focusRequest += 1
        }
    }

    /// Closes the panel by clicking Cookie's own menu bar item, the same
    /// toggle a person uses. Closing the window directly would leave the
    /// item thinking the panel is open, and swallow the next click on it.
    private func dismissPanel() {
        let button = NSApp.windows
            .filter { $0.className == "NSStatusBarWindow" }
            .lazy
            .compactMap { $0.contentView.flatMap(Self.statusButton(in:)) }
            .first
        if let button {
            button.performClick(nil)
        } else {
            panel?.close()
        }
    }

    private static func statusButton(in view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton { return button }
        return view.subviews.lazy.compactMap(statusButton(in:)).first
    }

    /// Closes the panel and brings up the main window, reopening it if it
    /// was closed. The panel goes first: once the main window takes over,
    /// the panel may already be gone and the toggle would bring it back.
    private func openMainWindow() {
        dismissPanel()
        openWindow(id: "main")
        NSApp.activate()
    }

    /// The day, centered between the arrows. Clicking it goes back to today;
    /// the button beside it opens the main window.
    private var header: some View {
        HStack(spacing: 4) {
            Button { step(by: -1) } label: {
                Image(systemName: "chevron.left").font(.body.weight(.medium))
            }
            .help("Previous day")
            .accessibilityLabel("Previous day")
            .dragArrowTarget(forward: false)

            Button { navigation.goToToday() } label: {
                // Fall back to a short month rather than wrapping.
                ViewThatFits(in: .horizontal) {
                    title(month: .wide)
                    title(month: .abbreviated)
                }
                .lineLimit(1)
                // Room for the open button on the right, matched on the
                // left so the date stays centered.
                .padding(.horizontal, 26)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Go to today")
            .overlay(alignment: .trailing) {
                Button(action: openMainWindow) {
                    Image(systemName: "macwindow").font(.callout)
                }
                .help("Open Cookie")
                .accessibilityLabel("Open Cookie")
            }

            Button { step(by: 1) } label: {
                Image(systemName: "chevron.right").font(.body.weight(.medium))
            }
            .help("Next day")
            .accessibilityLabel("Next day")
            .dragArrowTarget(forward: true)
        }
        .buttonStyle(HeaderButtonStyle())
        .foregroundStyle(.secondary)
    }

    private func title(month: Date.FormatStyle.Symbol.Month) -> some View {
        let date = navigation.selectedDay.date()
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(date.formatted(.dateTime.weekday(.wide)))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Text(date.formatted(.dateTime.month(month).day()))
                .font(.title3)
                .foregroundStyle(.secondary)
        }
    }
}

extension MenuBarView {
    private func step(by days: Int) {
        navigation.select(navigation.selectedDay.adding(days: days))
    }
}

/// Reports the window a view is in.
private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var onWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            DispatchQueue.main.async { [onWindow] in onWindow?(window) }
        }
    }
}

extension NSImage {
    /// Menu bar icon: a cookie with a bite out of it and chips punched
    /// through. A template image, so macOS tints it for light and dark menu
    /// bars and for the highlighted state.
    static let cookieMenuBarIcon: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius: CGFloat = 7.5

            context.setFillColor(NSColor.black.cgColor)
            context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                           width: radius * 2, height: radius * 2))

            // Everything below is cut out of the disk.
            context.setBlendMode(.clear)
            // The bite, from the upper right.
            let bite: CGFloat = 3.4
            context.fillEllipse(in: CGRect(x: center.x + 4.6 - bite, y: center.y - 6.4 - bite,
                                           width: bite * 2, height: bite * 2))
            // Chips, as (x, y, radius) offsets from the center.
            let chips: [(CGFloat, CGFloat, CGFloat)] = [
                (-3.3, -2.2, 1.3), (1.2, 0.6, 1.2), (-1.4, 3.6, 1.1), (3.6, 3.0, 1.0), (-4.2, 1.8, 0.8),
            ]
            for (dx, dy, r) in chips {
                context.fillEllipse(in: CGRect(x: center.x + dx - r, y: center.y + dy - r,
                                               width: r * 2, height: r * 2))
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Cookie"
        return image
    }()
}
