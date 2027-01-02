import Foundation
import MomentsCore
import Observation
import SwiftUI

/// Tracks changes to the partner's private chapter names `LocalDecision` key so
/// Mac views re-resolve titles and grey lines immediately without rebuilding the timeline.
@MainActor
@Observable
final class PrivateChapterNameStore {
    static let shared = PrivateChapterNameStore()
    private(set) var revision = 0
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: .libraryDecisionChanged, object: nil, queue: .main
        ) { [weak self] note in
            let key = note.object as? String
            guard key == nil || key == CrossDeviceSyncKeys.privateChapterNamesKey else { return }
            Task { @MainActor [weak self] in self?.revision &+= 1 }
        }
    }
}

/// Centralized Mac visibility, title resolution, and grey-line policy built
/// strictly on PS-6a's `SharingController` and `ChapterDisplayTitleResolver` APIs.
@MainActor
enum PrivateChapterNamePolicy {
    struct SheetRequest: Identifiable, Equatable { let id: String; let realTitle: String }

    static func canShowMenuItem(for tripID: String, sharing: SharingController?) -> Bool {
        sharing?.canSetPrivateChapterName(for: tripID) == true
    }

    static func viewer(for tripID: String, sharing: SharingController?) -> ChapterTitleViewer {
        _ = PrivateChapterNameStore.shared.revision
        guard let sharing, sharing.canSetPrivateChapterName(for: tripID) else { return .owner }
        return .partner(sharing.privateChapterNameLedger())
    }

    static func displayTitle(tripID: String, realTitle: String, sharing: SharingController?) -> String {
        ChapterDisplayTitleResolver.displayTitle(
            for: ChapterTitleTarget(tripID: tripID, realTitle: realTitle),
            viewer: viewer(for: tripID, sharing: sharing)
        )
    }

    static func displayTitle(for trip: Trip, sharing: SharingController?) -> String {
        displayTitle(tripID: trip.id, realTitle: trip.effectiveName, sharing: sharing)
    }

    static func hasAlias(for tripID: String, sharing: SharingController?) -> Bool {
        _ = PrivateChapterNameStore.shared.revision
        guard let sharing, sharing.canSetPrivateChapterName(for: tripID) else { return false }
        return sharing.privateChapterNameLedger().alias(for: tripID) != nil
    }

    static var offlineRefusalMessage: String {
        String(localized: "Wait for this shared chapter to finish syncing before renaming it for yourself.", table: "MainWindow")
    }

    static func greyLine(tripID: String, realTitle: String, sharing: SharingController?, ownerDisplayName: String?) -> String? {
        let target = ChapterTitleTarget(tripID: tripID, realTitle: realTitle)
        guard ChapterDisplayTitleResolver.ownerGreyLine(
            for: target,
            viewer: viewer(for: tripID, sharing: sharing),
            ownerDisplayName: ownerDisplayName
        ) != nil else { return nil }
        return ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: realTitle, ownerDisplayName: ownerDisplayName)
    }
}

/// Small native macOS sheet for the partner to give a received shared chapter
/// a private name only she sees, or restore the owner's original name.
struct PrivateChapterNameSheet: View {
    let tripID: String
    let realTitle: String
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(SharingController.self) private var sharing: SharingController?
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var draft = ""
    @State private var shown = FieldWords(.line)
    @FocusState private var fieldFocused: Bool

    private var hasExistingAlias: Bool { PrivateChapterNamePolicy.hasAlias(for: tripID, sharing: sharing) }
    private var realNameLine: String? { ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: realTitle, ownerDisplayName: partnerName) }

    var body: some View {
        PaperSheet(
            String(localized: "Rename for me", table: "MainWindow"),
            subtitle: String(localized: "Only you see this name. It syncs across your devices and is never shown to the owner.", table: "MainWindow")
        ) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("", text: $draft, prompt: Text(realTitle))
                    .textFieldStyle(.paper)
                    .focused($fieldFocused)
                    .read(by: shown, in: $draft, isFocused: fieldFocused)
                    .onSubmit { save() }
                    .accessibilityIdentifier("privateChapterName.field")
                if let realNameLine {
                    Text(realNameLine)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                        .accessibilityIdentifier("privateChapterName.greyLine")
                }
            }
        } footer: {
            if hasExistingAlias {
                Button(String(localized: "Restore original name", table: "MainWindow")) { restore() }
                    .accessibilityIdentifier("privateChapterName.restore")
            }
            Button(String(localized: "Cancel")) { close() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("privateChapterName.cancel")
            Button(String(localized: "Save")) { save() }
                .buttonStyle(.borderedProminent)
                .tint(Paper.accent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("privateChapterName.save")
        }
        .frame(width: 400)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("privateChapterName.sheet")
        .onAppear {
            draft = PrivateChapterNamePolicy.displayTitle(tripID: tripID, realTitle: realTitle, sharing: sharing)
            DispatchQueue.main.async { fieldFocused = true }
        }
    }

    private func save() { _ = sharing?.setPrivateChapterName(shown.now(draft), for: tripID, realName: realTitle); close() }
    private func restore() { _ = sharing?.setPrivateChapterName(nil, for: tripID, realName: realTitle); close() }
    private func close() { onDismiss?(); dismiss() }
}
