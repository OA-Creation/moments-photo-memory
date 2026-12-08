import SwiftUI

/// "Also import screenshots" under the folder picker's file list, right
/// above its Import button (maple 2026-12-06: people click straight through
/// on the right, so a box on the left goes unseen). The first time a line
/// above it says what the box is for.
struct ScreenshotChoiceAccessory: View {
    @State private var includes: Bool
    let explains: Bool
    let onChange: (Bool) -> Void

    init(includes: Bool, explains: Bool, onChange: @escaping (Bool) -> Void) {
        _includes = State(initialValue: includes)
        self.explains = explains
        self.onChange = onChange
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if explains {
                Text("Screenshots, like a saved chat, aren't imported unless you tick this.")
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScreenshotChoiceToggle(includes: $includes)
        }
        .frame(minWidth: 420, maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .onChange(of: includes) { _, value in onChange(value) }
    }
}

/// The box itself, the same in the folder picker and the Apple Photos
/// import window.
struct ScreenshotChoiceToggle: View {
    @Binding var includes: Bool

    var body: some View {
        Toggle("Also import screenshots", isOn: $includes)
            .toggleStyle(.checkbox)
            .help(String(localized: "Screenshots you bring in show like any other photo."))
            .accessibilityIdentifier("import.screenshots")
    }
}
