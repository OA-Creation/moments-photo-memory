import MomentsCore
import SwiftUI

/// The notices laid over the pages, most important first: no network,
/// a large batch coming down, an update needed (mock-ups C6, C7 and C11,
/// built in package U7). `PhoneStatus.notices` says which; this only shows
/// them. Placeholder: their words, without their look.
struct StatusLayer: View {
    @Environment(PhoneStatus.self) private var status

    var body: some View {
        VStack(alignment: .leading) {
            // One notice of each kind at most, so the kind names it.
            ForEach(status.notices, id: \.identifier) { (notice: StatusNotice) in
                notice.text
                    .accessibilityIdentifier(notice.identifier)
            }
        }
    }
}

private extension StatusNotice {
    @ViewBuilder
    var text: some View {
        switch self {
        case .updateNeeded:
            VStack(alignment: .leading) {
                Text("Update Moments to keep syncing")
                Text("A device is using a newer version of Moments. What you wrote is still on this iPhone and syncs after the update.")
            }
        // Counts go through String(localized:), as on the Mac: written as a
        // counted Text key, the translation export read them as "%@" and
        // missed the catalog's "%lld" entries.
        case .offline(let unsent):
            VStack(alignment: .leading) {
                Text("No connection")
                if unsent > 0 {
                    Text(String(localized: "\(unsent) memories are saved on this iPhone and sync once you're online."))
                }
            }
        case .syncing(let remaining):
            Text(String(localized: "Syncing, \(remaining) left"))
        }
    }

    var identifier: String {
        switch self {
        case .updateNeeded: "status.updateNeeded"
        case .offline: "status.offline"
        case .syncing: "status.syncing"
        }
    }
}
