import Foundation
import SwiftUI
import UIKit

/// Prepared CloudKit share invitation handed from `PhoneStatus` to the
/// Settings › Sharing view. In production `link` is the link that
/// lets in only the account invited, sent from any app; in demo and UI tests
/// `isSimulatedForTesting` triggers the test hook without opening the system
/// share sheet.
struct PhoneShareInvitationPayload: Identifiable {
    let id = UUID()
    let link: URL?
    let tripIDs: Set<String>
    let isSimulatedForTesting: Bool

    init(link: URL?, tripIDs: Set<String>, isSimulatedForTesting: Bool = false) {
        self.link = link
        self.tripIDs = tripIDs
        self.isSimulatedForTesting = isSimulatedForTesting
    }
}

/// Native iOS system share sheet (`UIActivityViewController`) for a prepared
/// invitation link (Q1 A, matching Mac's `NSSharingServicePicker`).
struct PhoneCloudShareSheet: UIViewControllerRepresentable {
    let link: URL
    var onComplete: @MainActor (Bool) -> Void = { _ in }

    static func makeActivityViewController(
        link: URL,
        onComplete: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [link], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in onComplete(completed) }
        }
        return controller
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        Self.makeActivityViewController(link: link, onComplete: onComplete)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
