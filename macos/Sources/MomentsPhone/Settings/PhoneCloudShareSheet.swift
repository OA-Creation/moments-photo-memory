import Foundation
import SwiftUI
import UIKit

/// Prepared CloudKit share invitation handed from `PhoneStatus` to the
/// Settings › Sharing view. In production `itemProvider` carries the
/// `NSItemProvider` registered with `registerCKShare` (Q1 A); in demo and UI
/// tests `isSimulatedForTesting` triggers the test hook without opening the
/// system share sheet.
struct PhoneShareInvitationPayload: Identifiable {
    let id = UUID()
    let itemProvider: NSItemProvider?
    let tripIDs: Set<String>
    let isSimulatedForTesting: Bool

    init(itemProvider: NSItemProvider?, tripIDs: Set<String>, isSimulatedForTesting: Bool = false) {
        self.itemProvider = itemProvider
        self.tripIDs = tripIDs
        self.isSimulatedForTesting = isSimulatedForTesting
    }
}

/// Native iOS system share sheet (`UIActivityViewController`) for a prepared
/// `CKShare` `NSItemProvider` (Q1 A, matching Mac's `NSSharingServicePicker`).
struct PhoneCloudShareSheet: UIViewControllerRepresentable {
    let itemProvider: NSItemProvider
    var onComplete: @MainActor (Bool) -> Void = { _ in }

    static func makeActivityViewController(
        itemProvider: NSItemProvider,
        onComplete: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [itemProvider], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in onComplete(completed) }
        }
        return controller
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        Self.makeActivityViewController(itemProvider: itemProvider, onComplete: onComplete)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
