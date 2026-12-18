import Foundation
import MomentsCore
import SwiftData
import SwiftUI

// MARK: - Manual Starred Chapter Epigraph Pull-Quote (C-10)

struct ChapterEpigraph: Equatable {
    let ref: String
    let text: String
    let isOwn: Bool
    let photoID: String?
}

/// Persists the single manually starred epigraph per chapter via `LocalDecision`
/// (`moments.trip.epigraph.<tripID>`). Never auto-extracts quotes.
enum ChapterEpigraphStore {
    static let keyPrefix = "moments.trip.epigraph."

    static func key(for tripID: String) -> String {
        keyPrefix + tripID
    }

    static func collectionRef(_ memoryID: String) -> String {
        "collection:\(memoryID)"
    }

    static func photoRef(_ memoryID: String) -> String {
        "photo:\(memoryID)"
    }

    static func epigraphRef(for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> String? {
        guard let raw = defaults.string(forKey: key(for: tripID))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    static func setEpigraph(_ ref: String?, for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) {
        let storageKey = key(for: tripID)
        if let ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            defaults.set(ref, forKey: storageKey)
        } else {
            defaults.removeObject(forKey: storageKey)
        }
    }

    @discardableResult
    static func toggleEpigraph(_ ref: String, for tripID: String, defaults: any DecisionStore = LibraryDecisions.shared) -> Bool {
        if epigraphRef(for: tripID, defaults: defaults) == ref {
            setEpigraph(nil, for: tripID, defaults: defaults)
            return false
        }
        setEpigraph(ref, for: tripID, defaults: defaults)
        return true
    }

    /// Resolves ONLY an explicitly pinned memory reference; returns `nil` when
    /// nothing is pinned or the referenced memory no longer exists.
    static func resolve(
        ref: String?,
        trip: TimelineTrip,
        collectionMemories: [CollectionMemory],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> ChapterEpigraph? {
        guard let ref, !ref.isEmpty else { return nil }
        if ref.hasPrefix("collection:") {
            let targetID = String(ref.dropFirst("collection:".count))
            let dayKeys = Set(trip.days.compactMap(\.memoryKey))
            guard let memory = collectionMemories.first(where: { candidate in
                candidate.id == targetID
                    && (candidate.scope == .trip ? candidate.scopeKey == trip.id : dayKeys.contains(candidate.scopeKey))
            }) else { return nil }
            let trimmed = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ChapterEpigraph(
                ref: ref,
                text: trimmed,
                isOwn: AuthorNames.isLocal(memory.authorAccountID),
                photoID: nil
            )
        }
        if ref.hasPrefix("photo:") {
            let targetID = String(ref.dropFirst("photo:".count))
            for item in trip.orderedItems {
                for snippet in item.memories where (snippet.memoryID.isEmpty ? snippet.id : snippet.memoryID) == targetID {
                    guard !item.isMasked(snippet, surface: .chapterRead, enabled: ritualsEnabled) else { return nil }
                    let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return ChapterEpigraph(
                        ref: ref,
                        text: trimmed,
                        isOwn: snippet.isOwn,
                        photoID: item.id
                    )
                }
            }
        }
        return nil
    }
}

struct ChapterEpigraphView: View {
    let epigraph: ChapterEpigraph
    let myName: String
    let partnerName: String
    let partnerFace: FaceObservation?
    let onOpenPhoto: (() -> Void)?
    let onRemove: () -> Void

    var body: some View {
        let accent = epigraph.isOwn ? Paper.accent : Paper.partner
        let author = AuthorNames.label(isOwn: epigraph.isOwn, myName: myName, partnerName: partnerName)
        HStack(alignment: .top, spacing: 14) {
            Rectangle()
                .fill(accent.opacity(0.65))
                .frame(width: 2)
                .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 6) {
                    Text(verbatim: "“")
                        .font(PaperType.title)
                        .foregroundStyle(accent.opacity(0.5))
                        .accessibilityHidden(true)
                    Text(epigraph.text)
                        .font(PaperType.title.italic())
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    if !epigraph.isOwn {
                        PartnerAvatarView(face: partnerFace, name: author, size: 16)
                    }
                    Text(verbatim: "— \(author)")
                        .font(.caption)
                        .foregroundStyle(accent)
                }
                .padding(.leading, 16)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .shadow(color: Paper.shadow.opacity(0.05), radius: 8, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .onTapGesture { onOpenPhoto?() }
        .contextMenu {
            if let onOpenPhoto {
                Button(action: onOpenPhoto) {
                    Label(String(localized: "Open photo"), systemImage: "photo")
                }
                Divider()
            }
            Button(action: onRemove) {
                Label(String(localized: "Remove Chapter Epigraph"), systemImage: "star.slash")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("trips.epigraph")
    }
}

// MARK: - Editorial Featured Blocks & Threaded Replies (A-01 Option 1A)

struct ChapterCommentSnapshot: Identifiable, Equatable, Sendable {
    let id: String
    let memoryID: String
    let parentCommentID: String?
    let text: String
    let isOwn: Bool
    let createdAt: Date

    nonisolated static func fetchGrouped(
        for memoryIDs: Set<String>,
        container: ModelContainer
    ) async -> [String: [ChapterCommentSnapshot]] {
        guard !memoryIDs.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            let context = ModelContext(container)
            let rows = (try? context.fetch(FetchDescriptor<Comment>())) ?? []
            var grouped: [String: [ChapterCommentSnapshot]] = [:]
            for row in rows where memoryIDs.contains(row.memoryID) {
                let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                grouped[row.memoryID, default: []].append(ChapterCommentSnapshot(
                    id: row.id,
                    memoryID: row.memoryID,
                    parentCommentID: row.parentCommentID,
                    text: trimmed,
                    isOwn: AuthorNames.isLocal(row.authorAccountID),
                    createdAt: row.createdAt
                ))
            }
            return grouped
        }.value
    }
}

struct ChapterCommentThread: Identifiable, Equatable {
    let root: ChapterCommentSnapshot
    let replies: [ChapterCommentSnapshot]
    var id: String { root.id }

    static func threads(_ comments: [ChapterCommentSnapshot]) -> [ChapterCommentThread] {
        let byID = Dictionary(comments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func rootID(of comment: ChapterCommentSnapshot) -> String {
            var current = comment
            var seen: Set<String> = [comment.id]
            while let parentID = current.parentCommentID, let parent = byID[parentID], seen.insert(parentID).inserted {
                current = parent
            }
            return current.id
        }
        let ordered = comments.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var replies: [String: [ChapterCommentSnapshot]] = [:]
        var roots: [ChapterCommentSnapshot] = []
        for comment in ordered {
            let root = rootID(of: comment)
            if root == comment.id {
                roots.append(comment)
            } else {
                replies[root, default: []].append(comment)
            }
        }
        return roots.map { ChapterCommentThread(root: $0, replies: replies[$0.id] ?? []) }
    }
}

/// Resolved display state for one photo memory in `TripsScreen.featuredMemoryColumn`,
/// backed by `BlindBoxVisibility` (`BlindBoxRules`) on `.chapterRead`.
struct ChapterFeaturedMemoryDisplay: Equatable, Sendable {
    let isMasked: Bool
    let text: String
    let showsComments: Bool
    let allowsEpigraph: Bool

    static func resolve(
        _ memory: TimelineMemorySnippet,
        among siblings: [TimelineMemorySnippet],
        ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
    ) -> ChapterFeaturedMemoryDisplay {
        if BlindBoxVisibility.shouldMask(
            memory,
            among: siblings,
            surface: .chapterRead,
            enabled: ritualsEnabled
        ) {
            return ChapterFeaturedMemoryDisplay(
                isMasked: true,
                text: BlindBoxVisibility.sealedPartnerPlaceholder,
                showsComments: false,
                allowsEpigraph: false
            )
        }
        return ChapterFeaturedMemoryDisplay(
            isMasked: false,
            text: memory.text,
            showsComments: true,
            allowsEpigraph: true
        )
    }
}

/// Splits a place's photos into editorial runs: photos with authored memories
/// promote to Featured blocks, while unwritten photos stay in compact gallery rows.
enum ChapterEditorialLayout {
    struct FeaturedEntry: Identifiable, Equatable {
        let item: TimelineItemSnapshot
        let stackCount: Int
        let memories: [TimelineMemorySnippet]
        /// Owning photo's memories keyed by `TimelineMemorySnippet.id` so a collapsed
        /// burst stack never evaluates one frame's sealed partner memory against a
        /// different burst frame's own memory.
        var siblingsBySnippetID: [String: [TimelineMemorySnippet]] = [:]
        var id: String { item.id }

        func display(
            for memory: TimelineMemorySnippet,
            ritualsEnabled: Bool = CoupleRitualsFlag.isEnabled
        ) -> ChapterFeaturedMemoryDisplay {
            let siblings = siblingsBySnippetID[memory.id] ?? item.memories
            return ChapterFeaturedMemoryDisplay.resolve(
                memory,
                among: siblings,
                ritualsEnabled: ritualsEnabled
            )
        }
    }

    struct GalleryItem: Identifiable, Equatable {
        let item: TimelineItemSnapshot
        let count: Int
        var id: String { item.id }
    }

    enum Block: Identifiable, Equatable {
        case featured(FeaturedEntry)
        case gallery([GalleryItem])

        var id: String {
            switch self {
            case let .featured(entry): return "featured.\(entry.id)"
            case let .gallery(items): return "gallery.\(items.first?.id ?? "")"
            }
        }
    }

    static func blocks(
        shownItems: [(item: TimelineItemSnapshot, count: Int)],
        allPlaceItems: [TimelineItemSnapshot],
        stackMembers: (String) -> [String] = { [$0] }
    ) -> [Block] {
        let placeByID = Dictionary(allPlaceItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [Block] = []
        var pendingGallery: [GalleryItem] = []

        func flushGallery() {
            guard !pendingGallery.isEmpty else { return }
            result.append(.gallery(pendingGallery))
            pendingGallery = []
        }

        for shown in shownItems {
            let memberIDs = shown.count > 1 ? stackMembers(shown.item.id) : [shown.item.id]
            var seenMemoryKeys = Set<String>()
            var authoredMemories: [TimelineMemorySnippet] = []
            var siblingsBySnippetID: [String: [TimelineMemorySnippet]] = [:]
            for memberID in memberIDs {
                let candidate = placeByID[memberID] ?? (memberID == shown.item.id ? shown.item : nil)
                guard let candidate else { continue }
                for snippet in candidate.memories {
                    let trimmed = snippet.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let dedupKey = snippet.memoryID.isEmpty ? snippet.id : snippet.memoryID
                    if seenMemoryKeys.insert(dedupKey).inserted {
                        authoredMemories.append(snippet)
                        siblingsBySnippetID[snippet.id] = candidate.memories
                    }
                }
            }
            if !authoredMemories.isEmpty {
                flushGallery()
                result.append(.featured(FeaturedEntry(
                    item: shown.item,
                    stackCount: shown.count,
                    memories: authoredMemories,
                    siblingsBySnippetID: siblingsBySnippetID
                )))
            } else {
                pendingGallery.append(GalleryItem(item: shown.item, count: shown.count))
            }
        }
        flushGallery()
        return result
    }
}
