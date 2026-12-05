import SwiftUI
import CookieCore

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
    nonisolated static let baselineOffset: CGFloat = 5
    #else
    static let ringSize: CGFloat = 22
    static let cookieSize: CGFloat = 27
    nonisolated static let baselineOffset: CGFloat = 7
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
