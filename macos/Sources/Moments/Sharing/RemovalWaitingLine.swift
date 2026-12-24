// high-risk: sharing: tells the person that removals from the share still wait
import MomentsCore
import SwiftUI

/// The Sync row's line for no connection, and below it, once something taken
/// out of the share has waited a minute, that the other person still has it
/// (`docs/design/approved/sync-trouble.md`).
struct RemovalWaitingLine<Line: View>: View {
    /// Since when the oldest removal has been waiting; nil when none is.
    let since: Date?
    @ViewBuilder let line: Line
    /// Counts up when the minute is over, so the page looks again.
    @State private var looks = 0

    var body: some View {
        let _ = looks
        VStack(alignment: .leading, spacing: 6) {
            line
            if SyncRemovalWait.secondsLeft(since: since, now: .now) == 0 {
                PaperStatus(.waiting, String(
                    localized: "Not removed for the other person yet. It will be once this Mac is online.",
                    table: "Settings"
                ))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("sharing.removal-waiting")
            }
        }
        .task(id: since) {
            while let left = SyncRemovalWait.secondsLeft(since: since, now: .now), left > 0 {
                try? await Task.sleep(for: .seconds(left))
                guard !Task.isCancelled else { return }
            }
            looks += 1
        }
    }
}
