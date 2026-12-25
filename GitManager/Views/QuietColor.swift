import SwiftUI

extension Color {
    /// For less important text. The system's secondary color is too faint for small text on the sidebar.
    static let quiet = Color.primary.opacity(0.75)
}

/// A problem in words. The color stays in the symbol; red or orange text is hard to read on white.
struct ProblemLabel: View {
    let text: String
    var color = Color.red

    var body: some View {
        Label { Text(text).textSelection(.enabled) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: text, initial: true) { AccessibilityNotification.Announcement(text).post() }
    }
}
