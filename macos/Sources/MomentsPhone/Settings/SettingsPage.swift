import MomentsCore
import SwiftUI

/// Settings, opened from the avatar at the top right of every tab (mock-up
/// A7, built in package U7). Placeholder.
struct SettingsPage: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                EmptyView()
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("settings")
    }
}
