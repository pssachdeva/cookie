import SwiftUI
import CookieCore

extension EnvironmentValues {
    /// Why changes in this run won't be saved, if they won't.
    @Entry public var saveProblem: TaskFile.LoadProblem? = nil
}

/// A strip above the entry field while saving is off, so changes never
/// look kept when they aren't.
public struct SaveProblemBanner: View {
    @Environment(\.saveProblem) private var problem
    /// Space around the banner, applied only while it shows, so the layout
    /// is untouched when there is nothing to say.
    let insets: EdgeInsets

    public init(insets: EdgeInsets = EdgeInsets()) {
        self.insets = insets
    }

    public var body: some View {
        if let problem {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.overdue)
                Text(Self.message(for: problem))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.overdue.opacity(0.12))
            )
            .accessibilityElement(children: .combine)
            .padding(insets)
        }
    }

    static func message(for problem: TaskFile.LoadProblem) -> String {
        switch problem {
        case .unreadable, .undecodable:
            "Cookie couldn't read its task file, so changes won't be saved or synced. Quit Cookie and check tasks.json; it has been left as it was."
        case .newerVersion:
            "These tasks were saved by a newer version of Cookie, so changes won't be saved or synced here. Update Cookie to keep editing."
        }
    }
}
