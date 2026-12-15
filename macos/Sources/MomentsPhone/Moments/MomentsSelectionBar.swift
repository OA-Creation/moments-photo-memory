import MomentsCore
import SwiftUI
import UIKit

/// Floating Liquid Glass batch action bar shown at the bottom of the Moments
/// grid while selecting (1:1 Apple Photos iOS 26/27 layout: round Share button
/// on the left, central "Show Selected (N)" capsule, round Favorite button on
/// the right).
struct MomentsSelectionBar: View {
    let selectedCount: Int
    let showSelectedOnly: Bool
    let targetFavorite: Bool
    let isPreparingShare: Bool
    let onShare: () -> Void
    let onToggleShowSelected: () -> Void
    let onToggleFavorite: () -> Void

    /// Space reserved below the grid so the last row clears the floating bar.
    static let reservedHeight: CGFloat = 76

    var body: some View {
        let hasSelection: Bool = selectedCount > 0
        let canShare: Bool = hasSelection && !isPreparingShare
        let canToggleShowSelected: Bool = hasSelection || showSelectedOnly
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                PhoneGlassButton(
                    "Share",
                    symbol: "square.and.arrow.up",
                    glass: .regular,
                    iconOnly: true,
                    isInteractiveGlass: canShare,
                    action: onShare
                )
                .disabled(!canShare)
                .opacity(canShare ? 1 : 0.4)
                .accessibilityIdentifier("moments.select.share")

                centralPill(canToggle: canToggleShowSelected)

                PhoneGlassButton(
                    targetFavorite ? "Favorite" : "Unfavorite",
                    symbol: targetFavorite ? "heart" : "heart.fill",
                    glass: hasSelection && !targetFavorite ? .prominent : .regular,
                    iconOnly: true,
                    isInteractiveGlass: hasSelection,
                    action: onToggleFavorite
                )
                .disabled(!hasSelection)
                .opacity(hasSelection ? 1 : 0.4)
                .accessibilityIdentifier("moments.select.favorite")
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("moments.select.bar")
    }

    @ViewBuilder
    private func centralPill(canToggle: Bool) -> some View {
        let title: String = showSelectedOnly
            ? String(localized: "Show All (\(selectedCount))")
            : String(localized: "Show Selected (\(selectedCount))")

        PhoneGlassButton(
            title,
            glass: showSelectedOnly ? .prominent : .regular,
            fillsWidth: true,
            isInteractiveGlass: canToggle,
            action: onToggleShowSelected
        )
        .monospacedDigit()
        .disabled(!canToggle)
        .opacity(canToggle ? 1 : 0.5)
        .accessibilityAddTraits(showSelectedOnly ? .isSelected : [])
        .accessibilityIdentifier("moments.select.showSelected")
    }
}

/// File-backed payload for presenting the native iOS share sheet for selected
/// photos without holding uncompressed full-resolution `UIImage` bitmaps in RAM.
struct MomentsSharePayload: Identifiable {
    let id = UUID()
    let fileURLs: [URL]
    let tempDirectory: URL
}

/// Streams selected photos into temporary JPEG files one by one so large batch
/// shares never keep all decoded full-resolution `UIImage` bitmaps in memory,
/// and deletes the staging directory immediately when cancelled.
enum MomentsShareExporter {
    static func targetLongEdge(photoCount: Int, displayScale: CGFloat) -> Int {
        let screenLongEdge: Int = max(1200, Int((800 * displayScale).rounded(.up)))
        return photoCount > 15 ? min(screenLongEdge, 1600) : min(screenLongEdge, 2048)
    }

    @MainActor
    static func exportFiles(
        photoIDs: [String],
        directory: URL,
        isStillActive: () -> Bool,
        onProgress: ((_ completed: Int, _ total: Int) -> Void)? = nil,
        loadImage: (String) async -> UIImage?
    ) async -> [URL] {
        guard !photoIDs.isEmpty, !Task.isCancelled, isStillActive() else { return [] }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return []
        }
        let totalCount: Int = photoIDs.count
        onProgress?(0, totalCount)
        var fileURLs: [URL] = []
        fileURLs.reserveCapacity(totalCount)
        for (index, id) in photoIDs.enumerated() {
            guard !Task.isCancelled, isStillActive() else {
                try? FileManager.default.removeItem(at: directory)
                return []
            }
            let resolved: UIImage? = await loadImage(id)
            guard !Task.isCancelled, isStillActive() else {
                try? FileManager.default.removeItem(at: directory)
                return []
            }
            if let image = resolved {
                let fileURL: URL = directory.appendingPathComponent(String(format: "moment-%04d.jpg", index + 1))
                let wrote: Bool = await Task.detached(priority: .userInitiated) {
                    autoreleasepool {
                        guard let jpegData: Data = image.jpegData(compressionQuality: 0.9) else { return false }
                        return (try? jpegData.write(to: fileURL, options: .atomic)) != nil
                    }
                }.value
                guard !Task.isCancelled, isStillActive() else {
                    try? FileManager.default.removeItem(at: directory)
                    return []
                }
                if wrote {
                    fileURLs.append(fileURL)
                }
            }
            onProgress?(index + 1, totalCount)
        }
        guard !Task.isCancelled, isStillActive(), !fileURLs.isEmpty else {
            try? FileManager.default.removeItem(at: directory)
            return []
        }
        return fileURLs
    }
}

/// System `UIActivityViewController` bridge for sharing selected photos.
struct MomentsShareActivityBridge: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
