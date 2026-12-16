import AppKit
import MomentsCore
import SwiftData
import SwiftUI

/// Warm-paper cover picker shared by the shelf card front print and the
/// chapter detail cover: Vision-ranked suggested covers first, then all
/// photos in the chapter, plus a reset back to automatic selection and
/// (on personal coding plans) a manual AI cover-pick button.
struct TripCoverPicker: View {
    let photos: [MediaItem]
    let shortlistIDs: [String]
    let memoryItemIDs: Set<String>
    let current: String?
    let canResetToAutomatic: Bool
    let onPick: (MediaItem) -> Void
    let onReset: () -> Void
    var onPickWithAI: (() async -> Void)? = nil
    @Environment(\.modelContext) private var modelContext
    @State private var favoriteIDs: Set<String> = []
    @State private var isPickingWithAI = false

    private static let tileSize: CGFloat = 76
    private static let gridSpacing: CGFloat = 6
    private static let gridWidth: CGFloat = 4 * tileSize + 3 * gridSpacing
    private let columns = Array(repeating: GridItem(.fixed(tileSize), spacing: gridSpacing), count: 4)

    private var suggestedPhotos: [MediaItem] {
        guard !shortlistIDs.isEmpty else { return [] }
        let byID = Dictionary(photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return shortlistIDs.prefix(CoverRanking.shortlistSize).compactMap { byID[$0] }
    }

    /// Caps the picker's scroll height so it fits cleanly inside compact
    /// (652pt-tall) windows below the cover without protruding past the bottom edge.
    static func maxScrollHeight(windowHeight: CGFloat?) -> CGFloat {
        guard let windowHeight, windowHeight > 0 else { return 296 }
        let coverHeight = min(
            ChapterCoverMetrics.maximumHeight,
            max(ChapterCoverMetrics.minimumHeight, (windowHeight * ChapterCoverMetrics.pageShare).rounded())
        )
        return min(360, max(180, windowHeight - coverHeight - 104))
    }

    private func estimatedHeight(suggestedCount: Int) -> CGFloat {
        let allRows = CGFloat((photos.count + 3) / 4)
        var total = allRows * (Self.tileSize + Self.gridSpacing) + 28
        if suggestedCount > 0 {
            let suggestedRows = CGFloat((suggestedCount + 3) / 4)
            total += suggestedRows * (Self.tileSize + Self.gridSpacing) + 42
        }
        let windowHeight = NSApp.mainWindow?.contentLayoutRect.height ?? NSApp.keyWindow?.contentLayoutRect.height
        return min(max(total, 110), Self.maxScrollHeight(windowHeight: windowHeight))
    }

    var body: some View {
        let suggested = suggestedPhotos
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(String(localized: "Choose the cover"))
                    .font(.headline)
                    .foregroundStyle(Paper.ink)
                Spacer(minLength: 8)
                Button(action: onReset) {
                    Text(String(localized: "Use automatic cover"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(canResetToAutomatic ? Paper.accent : Paper.muted.opacity(0.6))
                }
                .buttonStyle(.plain)
                .disabled(!canResetToAutomatic)
                .accessibilityIdentifier("chapter.cover.reset")
            }

            if let onPickWithAI {
                Button {
                    guard !isPickingWithAI else { return }
                    isPickingWithAI = true
                    Task {
                        await onPickWithAI()
                        isPickingWithAI = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isPickingWithAI {
                            WaitingLine(text: String(localized: "Working…"))
                        } else {
                            Image(systemName: "sparkles")
                                .accessibilityHidden(true)
                            Text(String(localized: "Let AI pick a cover", table: "Settings"))
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Paper.accent)
                }
                .buttonStyle(.plain)
                .disabled(isPickingWithAI)
                .accessibilityIdentifier("chapter.cover.aiPick")
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !suggested.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            sectionHeader(String(localized: "Suggested covers"), count: suggested.count)
                            LazyVGrid(columns: columns, spacing: Self.gridSpacing) {
                                ForEach(suggested, id: \.id) { item in
                                    coverTile(item: item, identifierPrefix: "trips.cover.suggested", showBadges: true)
                                }
                            }
                        }
                        Paper.line
                            .frame(height: 1)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader(String(localized: "All photos"), count: photos.count)
                        LazyVGrid(columns: columns, spacing: Self.gridSpacing) {
                            ForEach(photos, id: \.id) { item in
                                coverTile(item: item, identifierPrefix: "trips.cover.pick", showBadges: false)
                            }
                        }
                    }
                }
            }
            .frame(width: Self.gridWidth, height: estimatedHeight(suggestedCount: suggested.count))
        }
        .padding(14)
        .task {
            favoriteIDs = ChapterCoverRunner.favoriteIDs(modelContext)
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.muted)
            Spacer(minLength: 8)
            Text(verbatim: "\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Paper.muted)
        }
    }

    private func coverTile(item: MediaItem, identifierPrefix: String, showBadges: Bool) -> some View {
        TripCoverPickerTile(
            item: item,
            tileSize: Self.tileSize,
            isCurrent: item.id == current,
            isFavorite: showBadges && favoriteIDs.contains(item.id),
            hasMemory: showBadges && memoryItemIDs.contains(item.id),
            identifier: "\(identifierPrefix).\(item.id)",
            onPick: { onPick(item) }
        )
    }
}

private struct TripCoverPickerTile: View {
    let item: MediaItem
    let tileSize: CGFloat
    let isCurrent: Bool
    let isFavorite: Bool
    let hasMemory: Bool
    let identifier: String
    let onPick: () -> Void
    @Environment(\.locale) private var locale
    @State private var isHovering = false

    private var accessibilityText: String {
        let kindLabel = item.kind == .video ? String(localized: "Video") : String(localized: "Photo")
        if let date = item.captureDate {
            return "\(kindLabel), \(date.formatted(.dateTime.month().day().hour().minute().locale(locale)))"
        }
        return kindLabel
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
        Button(action: onPick) {
            ThumbnailView(item: item, width: Int(tileSize), height: Int(tileSize))
                .frame(width: tileSize, height: tileSize)
                .clipShape(shape)
                .overlay {
                    if isCurrent {
                        shape.stroke(Paper.accent, lineWidth: 2.5)
                    } else if isHovering {
                        shape.stroke(Paper.accent.opacity(0.65), lineWidth: 2)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isCurrent {
                        Circle()
                            .fill(Paper.accent)
                            .frame(width: 18, height: 18)
                            .overlay {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                            .shadow(color: Paper.shadow.opacity(0.25), radius: 2, y: 1)
                            .padding(5)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if isFavorite || hasMemory {
                        HStack(spacing: 3) {
                            if isFavorite {
                                Image(systemName: "heart.fill")
                            }
                            if hasMemory {
                                Image(systemName: "text.quote")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Paper.shadow.opacity(0.55), in: Capsule())
                        .padding(4)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}
