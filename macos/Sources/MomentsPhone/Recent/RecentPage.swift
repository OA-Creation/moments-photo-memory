import MomentsCore
import SwiftUI

/// The Recent tab in stage 1 (mock-ups A2 and N1): "What's new" (what the
/// other person wrote) and "Not written yet" (shared chapters with photos
/// waiting for a memory), plus the floating glass bar when new partner
/// memories arrive while the app is open. All selection and grouping rules
/// live in `MomentsCore.RecentFeed`; this view only reads the shared products
/// from the environment and lays them out.
struct RecentPage: View {
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneStatus.self) private var status
    @Environment(PhoneActions.self) private var actions
    @Environment(PhoneRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var readIDs: Set<String> = []
    @State private var knownPartnerMemoryIDs: Set<String>?
    @State private var partnerArrival: RecentPartnerArrival?

    var body: some View {
        let shelfState: ChaptersShelfState = status.shelf(hasChapters: shelf.mayHoldChapters)
        let inputs = buildInputs()
        let feed: RecentFeed = RecentFeed.build(
            activities: inputs.activities,
            chapters: inputs.chapters,
            readIDs: readIDs
        )
        let partnerName: String = AuthorNames.label(isOwn: false)
        let currentPartnerIDs: Set<String> = RecentFeed.partnerMemoryIDs(in: inputs.activities)

        ZStack(alignment: .bottom) {
            Paper.canvas.ignoresSafeArea()
            content(shelfState: shelfState, feed: feed, partnerName: partnerName)
            if let arrival = partnerArrival {
                RecentPartnerToastView(arrival: arrival, partnerName: partnerName) {
                    openArrival(arrival)
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.bottom, 12)
                .transition(toastTransition)
            }
        }
        .foregroundStyle(Paper.ink)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if shelf.isBuilt, knownPartnerMemoryIDs == nil {
                knownPartnerMemoryIDs = currentPartnerIDs
            }
        }
        .onChange(of: shelf.isBuilt) { (_: Bool, built: Bool) in
            if built {
                recordOrDetectPartnerMemories(currentIDs: currentPartnerIDs, activities: inputs.activities)
            }
        }
        .onChange(of: currentPartnerIDs) { (_: Set<String>, updated: Set<String>) in
            guard shelf.isBuilt else { return }
            recordOrDetectPartnerMemories(currentIDs: updated, activities: inputs.activities)
        }
        .task(id: partnerArrival) {
            guard partnerArrival != nil else { return }
            try? await Task.sleep(for: .seconds(RecentFeed.toastLifetime))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.fadeOut) {
                partnerArrival = nil
            }
        }
    }

    @ViewBuilder
    private func content(shelfState: ChaptersShelfState, feed: RecentFeed, partnerName: String) -> some View {
        if shelfState == .noSharedChapters {
            NoSharedChaptersView()
        } else if !shelf.isBuilt {
            WaitingIndicator()
        } else if shelf.cards.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if shelfState == .joining {
                        JoiningBanner()
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    }
                    pageHeader
                    PaperEmptyState(
                        symbol: "clock",
                        title: String(localized: "No chapters yet")
                    )
                    .padding(.horizontal, PhoneMetrics.screenInset)
                    .accessibilityIdentifier("recent.empty")
                }
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if shelfState == .joining {
                        JoiningBanner()
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    }
                    pageHeader
                    if !feed.updates.isEmpty {
                        whatsNewSection(updates: feed.updates, partnerName: partnerName)
                    }
                    if !feed.unwritten.isEmpty {
                        unwrittenSection(chapters: feed.unwritten)
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
        }
    }

    private var pageHeader: some View {
        Text("Recent")
            .font(PaperType.hero)
            .foregroundStyle(Paper.ink)
            .padding(.horizontal, PhoneMetrics.textInset)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("recent.title")
    }

    private func whatsNewSection(updates: [RecentUpdateRow], partnerName: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What's new")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, PhoneMetrics.textInset)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.whatsNew.heading")

            VStack(spacing: 0) {
                ForEach(Array(updates.enumerated()), id: \.element.id) { (index: Int, row: RecentUpdateRow) in
                    if index > 0 {
                        Rectangle()
                            .fill(Paper.line)
                            .frame(height: 0.5)
                            .padding(.horizontal, 14)
                            .accessibilityHidden(true)
                    }
                    RecentUpdateRowView(row: row, partnerName: partnerName) {
                        openUpdate(row)
                    }
                }
            }
            .phoneCard(padding: 0)
            .padding(.horizontal, PhoneMetrics.screenInset)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("recent.whatsNew.card")
        }
    }

    private func unwrittenSection(chapters: [RecentUnwrittenChapter]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Not written yet")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .padding(.horizontal, PhoneMetrics.textInset)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("recent.unwritten.heading")

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(chapters) { (chapter: RecentUnwrittenChapter) in
                        RecentUnwrittenCardView(chapter: chapter) {
                            router.recentPath.append(.photo(chapter.photoID, memoryID: nil))
                        }
                    }
                }
                .padding(.horizontal, PhoneMetrics.screenInset)
            }
        }
    }

    private var toastTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .scale(scale: MotionTiming.minimumEntryScale).combined(with: .opacity)
    }

    private func openUpdate(_ row: RecentUpdateRow) {
        for id in row.itemIDs {
            readIDs.insert(id)
        }
        switch row {
        case .single(let item):
            router.recentPath.append(.photo(item.photoID, memoryID: item.memoryID))
        case .chapterSummary(let summary):
            router.recentPath.append(.chapter(summary.chapterID))
        }
    }

    private func openArrival(_ arrival: RecentPartnerArrival) {
        readIDs.insert(arrival.memoryID)
        withAnimation(Motion.fadeOut) {
            partnerArrival = nil
        }
        router.recentPath.append(.photo(arrival.photoID, memoryID: arrival.memoryID))
    }

    private func recordOrDetectPartnerMemories(currentIDs: Set<String>, activities: [RecentActivityInput]) {
        if knownPartnerMemoryIDs == nil {
            knownPartnerMemoryIDs = currentIDs
            return
        }
        let arrived: RecentPartnerArrival? = RecentFeed.detectNewPartnerMemories(
            previousIDs: knownPartnerMemoryIDs,
            current: activities
        )
        knownPartnerMemoryIDs = knownPartnerMemoryIDs?.union(currentIDs) ?? currentIDs
        if let arrived {
            let showAnimation: Animation = reduceMotion ? Motion.fadeIn : Animation.tempo(.glass)
            withAnimation(showAnimation) {
                partnerArrival = arrived
            }
        }
    }

    private func buildInputs() -> (activities: [RecentActivityInput], chapters: [RecentChapterInput]) {
        var activities: [RecentActivityInput] = []
        var chapters: [RecentChapterInput] = []

        for card in shelf.cards {
            guard let chapter = shelf.chapter(id: card.id) else { continue }
            var photoInputs: [RecentPhotoInput] = []
            photoInputs.reserveCapacity(chapter.orderedItems.count)

            for photo in chapter.orderedItems {
                let hasWritten: Bool = photo.memories.contains { (memory: TimelineMemorySnippet) -> Bool in
                    !memory.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                photoInputs.append(RecentPhotoInput(id: photo.id, hasWrittenMemory: hasWritten))

                for memory in photo.memories {
                    let resolvedMemoryID: String = memory.memoryID.isEmpty ? memory.id : memory.memoryID
                    if !memory.isOwn {
                        activities.append(RecentActivityInput(
                            id: resolvedMemoryID,
                            kind: .memory,
                            isOwn: false,
                            chapterID: chapter.id,
                            chapterName: chapter.name,
                            photoID: photo.id,
                            memoryID: resolvedMemoryID,
                            text: memory.text,
                            writtenAt: nil,
                            sortDate: photo.date ?? chapter.startDate
                        ))
                    }
                    guard !memory.memoryID.isEmpty else { continue }
                    let comments: [PhoneComment] = actions.comments(for: memory.memoryID)
                    let ownCommentIDs: Set<String> = Set(comments.filter(\.isOwn).map(\.id))
                    for comment in comments where !comment.isOwn {
                        if let parentID = comment.parentCommentID {
                            guard ownCommentIDs.contains(parentID) else { continue }
                            activities.append(RecentActivityInput(
                                id: comment.id,
                                kind: .reply,
                                isOwn: false,
                                chapterID: chapter.id,
                                chapterName: chapter.name,
                                photoID: photo.id,
                                memoryID: memory.memoryID,
                                text: comment.text,
                                writtenAt: comment.createdAt,
                                sortDate: comment.createdAt
                            ))
                        } else if memory.isOwn {
                            activities.append(RecentActivityInput(
                                id: comment.id,
                                kind: .comment,
                                isOwn: false,
                                chapterID: chapter.id,
                                chapterName: chapter.name,
                                photoID: photo.id,
                                memoryID: memory.memoryID,
                                text: comment.text,
                                writtenAt: comment.createdAt,
                                sortDate: comment.createdAt
                            ))
                        }
                    }
                }
            }

            chapters.append(RecentChapterInput(
                chapterID: chapter.id,
                chapterName: chapter.name,
                photos: photoInputs
            ))
        }

        return (activities, chapters)
    }
}
