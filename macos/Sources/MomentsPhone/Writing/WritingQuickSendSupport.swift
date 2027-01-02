import MomentsCore
import SwiftUI
import UIKit

/// Lock-protected boolean shared between `@MainActor` `WritingPage` and the background
/// `OnDemandFaceMatcher` actor so async face matches never overwrite manual recipient picks.
final class QuickSendManualFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var manual = false

    var isManual: Bool {
        lock.lock()
        defer { lock.unlock() }
        return manual
    }

    func setManual(_ value: Bool) {
        lock.lock()
        manual = value
        lock.unlock()
    }
}

extension DailySendImageSource {
    /// The picture of the photo on the page. iOS empties the memory cache while
    /// the app is in the background, so a picture that is not there now is
    /// loaded again when the send goes out. The closure holds `deck` itself:
    /// the page is closed by then.
    @MainActor
    static func photo(
        id: String, longEdgePixels: Int,
        deck: PhoneRecentPhotoDeck?, thumbnails: PhoneThumbnails, shelf: ChapterShelf
    ) -> DailySendImageSource {
        let cached: @MainActor @Sendable () -> UIImage? = {
            deck?.bestCachedImage(for: id, thumbnails: thumbnails, shelf: shelf)
                ?? thumbnails.bestCachedImage(for: deck?.libraryPhotoID(for: id, in: shelf) ?? id)
        }
        let shown: UIImage? = cached()
        let load: @MainActor @Sendable () async -> UIImage? = {
            if let deck {
                let loader: PhoneLocalPhotoImageLoader = deck.makeImageLoader(thumbnails: thumbnails, shelf: shelf)
                if let image = await loader.loadImage(id, longEdgePixels) { return image }
            }
            let libraryID: String = deck?.libraryPhotoID(for: id, in: shelf) ?? id
            if let image = await thumbnails.image(for: libraryID, longEdgePixels: longEdgePixels) { return image }
            return cached()
        }
        return .deferred {
            var picture: UIImage? = shown
            if picture == nil { picture = await load() }
            return picture?.jpegData(compressionQuality: 0.9)
        }
    }
}

extension DailySendImageSource {
    /// The picture of a draft that did not go out, found by the photo's IDs: its
    /// page is closed, and the app may have been quit since. A photo in Recently
    /// Deleted is not on the shelf and so is not sent.
    @MainActor
    static func photo(
        of draft: DailySendDraft, thumbnails: PhoneThumbnails, shelf: ChapterShelf,
        recentPhotos: @escaping @MainActor @Sendable () -> RecentPhotosController = { RecentPhotosController() }
    ) -> DailySendImageSource {
        let sentID: String? = draft.photosLocalIdentifier
        let photoIDs: [String] = [sentID].compactMap { $0 } + (draft.otherPhotoIDs ?? [])
        let load: @MainActor @Sendable () async -> Data? = {
            for photoID in photoIDs {
                let libraryID: String = shelf.primaryPhotoID(for: photoID)
                guard shelf.photo(id: libraryID) != nil else { continue }
                let image: UIImage? = await thumbnails.image(for: libraryID, longEdgePixels: SharedPreview.maxPixelSize)
                if let image { return image.jpegData(compressionQuality: 0.9) }
            }
            guard let sentID else { return nil }
            let image: UIImage? = await recentPhotos().image(forLocalIdentifier: sentID, longEdgePixels: SharedPreview.maxPixelSize)
            return image?.jpegData(compressionQuality: 0.9)
        }
        return .deferred { await load() }
    }
}

/// Compact quick-send footer inside `WritingPage`'s typing capsule (behind `DailyCirclesFlag`):
/// displays on-device face-match preselect notice, group-photo degrade badge, and calm
/// 5-second undo / chapter-isolation reminder.
struct WritingQuickSendHintBar: View {
    let state: DailyQuickSendState
    var errorMessage: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let errorMessage, !errorMessage.isEmpty {
                PaperStatus(.problem, errorMessage)
                    .accessibilityIdentifier("writing.quickSend.error")
            }

            if state.isAutoPreselected, !state.matchedPersonNames.isEmpty {
                let names = ListFormatter.localizedString(byJoining: state.matchedPersonNames)
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                        .accessibilityHidden(true)
                    Text("Matched \(names) on this device · Tap × to remove", tableName: "Recent")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                }
                .accessibilityIdentifier("writing.quickSend.autoMatchHint")
            }

            HStack(spacing: 8) {
                if state.isDegradedGroupPhoto {
                    Text("Includes others · Tap Send", tableName: "Recent")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Paper.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Paper.accent.opacity(0.10), in: Capsule())
                        .accessibilityIdentifier("writing.quickSend.degradedBadge")
                } else if !state.showsCheckmark {
                    Text("5 s undo", tableName: "Recent")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
                Spacer(minLength: 4)
                if !state.showsCheckmark {
                    Text("Not added to chapters", tableName: "Recent")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
            }
        }
        .padding(.top, 2)
    }
}

/// Presents iOS's native `UIActivityViewController` for scrubbed 0-EXIF warm-paper
/// external share cards (WeChat / Messages / AirDrop) or iCloud circle invite links.
struct WritingExternalShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Identifies active circle sheet modal on `WritingPage`.
struct WritingCircleSheetPresentation: Identifiable, Equatable {
    let id = UUID()
    let mode: CircleManageSheet.Mode
}

/// Pure, unit-testable decision & safety helpers for `WritingPage` quick-send sheet CTAs.
enum WritingQuickSendActions {
    /// Safely creates a circle through `quickSend`, throwing `CircleSharingError.notReady`
    /// instead of force-unwrapping when `daily?.quickSend` is unavailable.
    @MainActor
    static func createCircle(
        name: String,
        ownerDisplayName: String,
        quickSend: PhoneDailyQuickSend?
    ) async throws -> PhoneDailyCircleInfo {
        guard let quickSend else { throw CircleSharingError.notReady }
        return try await quickSend.createCircle(name: name, ownerDisplayName: ownerDisplayName)
    }

    /// True when tapping `RecipientPickerSheet`'s primary CTA (`"Send to “…”"` or
    /// `"Save for Only Me"`) should immediately trigger quick-send / local save.
    static func shouldSendOnPickerConfirm(state: DailyQuickSendState) -> Bool {
        state.showsCheckmark || !state.selectedSharedOptions.isEmpty
    }

    /// True when closing `CircleManageSheet` should immediately send to the newly created circle.
    static func shouldSendAfterCircleCreate(mode: CircleManageSheet.Mode, didCreate: Bool) -> Bool {
        didCreate && mode == .create(sendAfterCreating: true)
    }

    /// Computes up to 2 initials for `UndoSendBanner`: preserves both initials for
    /// a single selected target (such as `"Us"` -> `["M", "S"]` or a 2-member circle),
    /// and takes the leading initial from each target when multi-selecting circles.
    static func bannerAvatarInitials(for options: [DailyRecipientOption]) -> [String] {
        if options.count == 1, let single = options.first {
            return Array(single.avatarInitials.prefix(2))
        }
        return options.prefix(2).compactMap { $0.avatarInitials.first }
    }

    /// Maps `DailySendError` to user-facing inline feedback for `WritingPage`.
    /// Benign double-tap deduplication (`.duplicateDraftID`) and disabled-flag
    /// gates stay silent; real failures surface calm recovery text while keeping
    /// the user's draft intact.
    static func failureMessage(for error: DailySendError) -> String? {
        switch error {
        case .duplicateDraftID, .featureDisabled:
            return nil
        case .invalidRecipients:
            return String(localized: "Choose recipients", table: "Recent")
        case .invalidDraftID, .previewRenderFailed, .targetSlotUnavailable, .persistenceFailed, .dispatchFailed:
            return String(localized: "Could not send this photo right now. Check iCloud and try again.", table: "Recent")
        }
    }
}
