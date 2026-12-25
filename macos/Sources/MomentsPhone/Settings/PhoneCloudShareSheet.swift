import Foundation
import SwiftUI
import UIKit

/// Prepared CloudKit share invitation handed from `PhoneStatus` to the
/// Settings › Sharing view. In production `link` is the one-time link that
/// works from any app, a chat app included; in demo and UI tests
/// `isSimulatedForTesting` triggers the test hook without opening the system
/// share sheet.
struct PhoneShareInvitationPayload: Identifiable {
    let id = UUID()
    let link: URL?
    let tripIDs: Set<String>
    let isSimulatedForTesting: Bool
    /// The picture with the link in its code; without one the plain link goes out.
    var card: CGImage?

    init(link: URL?, tripIDs: Set<String>, isSimulatedForTesting: Bool = false, card: CGImage? = nil) {
        self.card = card
        self.link = link
        self.tripIDs = tripIDs
        self.isSimulatedForTesting = isSimulatedForTesting
    }
}

/// Native iOS system share sheet (`UIActivityViewController`) for a prepared
/// invitation link (Q1 A, matching Mac's `NSSharingServicePicker`), or for
/// its card alone: a chat app takes a picture or a link, not both.
struct PhoneCloudShareSheet: UIViewControllerRepresentable {
    let link: URL
    var card: CGImage?
    var onComplete: @MainActor (Bool) -> Void = { _ in }

    /// "Save to Files" has no public constant.
    static let saveToFiles = UIActivity.ActivityType("com.apple.DocumentManagerUICore.SaveToFiles")

    static func makeActivityViewController(
        link: URL,
        card: CGImage? = nil,
        onComplete: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> UIActivityViewController {
        let item: Any
        if let card { item = UIImage(cgImage: card, scale: InvitationCard.scale, orientation: .up) } else { item = link }
        let controller = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        // The sender's own Photos and Files must not keep a picture of the link.
        if card != nil { controller.excludedActivityTypes = [.saveToCameraRoll, .assignToContact, saveToFiles] }
        controller.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in onComplete(completed) }
        }
        return controller
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        Self.makeActivityViewController(link: link, card: card, onComplete: onComplete)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
