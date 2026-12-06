import MomentsCore
import SwiftUI

/// The first screen while this phone is signed out of iCloud (mock-up C1,
/// built in package U6). `PhoneStatus.entry` decides when it shows.
/// Placeholder: the words of the mock-up, without its look.
struct WelcomePage: View {
    var body: some View {
        PaperEmptyState(
            symbol: "paperplane",
            title: String(localized: "Sign in to iCloud first"),
            message: String(localized: "Memories are kept in your own iCloud, and only the two of you can see them. Sign in under Settings › Apple Account, then come back here.")
        ) {
            EmptyView()
        }
        .accessibilityIdentifier("welcome.signIn")
    }
}

/// The Chapters page when this account shares nothing yet and the library
/// holds no chapter (mock-up C2, built in package U6).
struct NoSharedChaptersView: View {
    var body: some View {
        PaperEmptyState(
            symbol: "paperplane",
            title: String(localized: "No shared chapters yet"),
            message: String(localized: "Choose the chapters to share and invite your partner in Moments on your Mac, and they appear here.")
        ) {
            Text("Did your partner invite you? Open the link they sent on this iPhone to join.")
        }
        .accessibilityIdentifier("chapters.noShared")
    }
}

/// Over the Chapters page while an accepted invitation brings the shared
/// chapters in for the first time (mock-up C3, built in package U6).
struct JoiningBanner: View {
    var body: some View {
        Text("Joining the shared chapters. The photos appear here in a moment.")
            .accessibilityIdentifier("chapters.joining")
    }
}
