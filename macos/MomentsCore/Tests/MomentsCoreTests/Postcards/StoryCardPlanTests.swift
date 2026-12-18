import Foundation
import MomentsCore
import Testing

struct StoryCardPlanTests {
    @Test func storyCardPrefersChapterMemoryAndHonorsPartnerToggle() {
        let input = StoryCardInput(
            title: "Kyoto Autumn",
            dateRangeText: "Nov 18 – 22",
            statsText: "5 days · 42 photos",
            placeName: "Kyoto",
            myName: "Alex",
            partnerName: "Sam",
            quotes: [
                StoryCardQuoteCandidate(text: "Warm roasted chestnuts on the walk home.", isOwn: false, isChapterMemory: true),
                StoryCardQuoteCandidate(text: "Evening breeze along the river.", isOwn: true, isChapterMemory: false),
            ]
        )

        let withPartner = StoryCardPlan.build(input: input, options: StoryCardOptions())
        #expect(withPartner.aspect == .story9x16)
        #expect(withPartner.subtitle == "Nov 18 – 22 · 5 days · 42 photos")
        #expect(withPartner.quote == "Warm roasted chestnuts on the walk home.")
        #expect(withPartner.quoteAuthor == "Sam")
        #expect(withPartner.quoteIsOwn == false)
        #expect(withPartner.footerMeta == "Kyoto · Alex & Sam")

        var ownOnlyOptions = StoryCardOptions(aspect: .print4x5, includesHighlightMemory: true, includesPartnerWriting: false)
        let ownOnly = StoryCardPlan.build(input: input, options: ownOnlyOptions)
        #expect(ownOnly.aspect == .print4x5)
        #expect(ownOnly.aspect.pixelHeight == 1_350)
        #expect(ownOnly.quote == "Evening breeze along the river.")
        #expect(ownOnly.quoteAuthor == "Alex")
        #expect(ownOnly.quoteIsOwn == true)
        #expect(ownOnly.footerMeta == "Kyoto · Alex")

        ownOnlyOptions.includesHighlightMemory = false
        let noQuote = StoryCardPlan.build(input: input, options: ownOnlyOptions)
        #expect(noQuote.quote == nil)
        #expect(noQuote.quoteAuthor == nil)
    }

    @Test func storyCardTruncatesLongQuotesCleanly() {
        let longText = String(repeating: "a", count: 200)
        let input = StoryCardInput(
            title: "Long Walk",
            quotes: [StoryCardQuoteCandidate(text: longText, isOwn: true)]
        )
        let built = StoryCardPlan.build(input: input)
        #expect(built.quote?.count == StoryCardPlan.maxQuoteCharacters)
        #expect(built.quote?.hasSuffix("…") == true)
    }

    @Test func memoryBookOptionsPartnerWritingToggleFiltersPartnerContent() {
        let doc = MemoryBookDocument(
            title: "Lisbon",
            chapterMemories: [MemoryBookNote(text: "My intro", isOwn: true), MemoryBookNote(text: "Partner intro", isOwn: false)],
            days: [
                MemoryBookDay(
                    id: "d1",
                    memories: [MemoryBookNote(text: "My day note", isOwn: true), MemoryBookNote(text: "Partner day note", isOwn: false)],
                    placeNotes: [MemoryBookPlaceNote(placeName: "Alfama", text: "Partner tip", isOwn: false)],
                    photos: [
                        MemoryBookPhoto(
                            id: "p1",
                            memories: [
                                MemoryBookMemory(
                                    text: "My memory", isOwn: true,
                                    comments: [
                                        MemoryBookComment(text: "Partner reply", isOwn: false, depth: 0),
                                        MemoryBookComment(text: "My follow-up", isOwn: true, depth: 1),
                                    ]
                                ),
                                MemoryBookMemory(text: "Partner memory", isOwn: false),
                            ]
                        ),
                        MemoryBookPhoto(id: "p2", memories: [MemoryBookMemory(text: "Only partner wrote", isOwn: false)]),
                    ]
                ),
            ]
        )

        let defaultPrepared = MemoryBookPlan.prepared(doc, options: MemoryBookOptions())
        #expect(defaultPrepared.chapterMemories.count == 2)
        #expect(defaultPrepared.photos.count == 2)

        let ownOnly = MemoryBookPlan.prepared(doc, options: MemoryBookOptions(includesPartnerWriting: false))
        #expect(ownOnly.chapterMemories.map(\.text) == ["My intro"])
        #expect(ownOnly.days.first?.memories.map(\.text) == ["My day note"])
        #expect(ownOnly.days.first?.placeNotes.isEmpty == true)
        #expect(ownOnly.photos.map(\.id) == ["p1"])
        #expect(ownOnly.photos.first?.memories.map(\.text) == ["My memory"])
        #expect(ownOnly.photos.first?.memories.first?.comments.map(\.text) == ["My follow-up"])
        #expect(ownOnly.photos.first?.memories.first?.comments.first?.depth == 0)
    }

    @Test func memoryBookBoundedCapsLargeChaptersPrioritizesMemoriesAndCountsRespectPartner() {
        let photos: [MemoryBookPhoto] = (0..<140).map { idx in
            var memories: [MemoryBookMemory] = []
            if idx >= 130 && idx < 135 {
                memories.append(MemoryBookMemory(text: "Own memory \(idx)", isOwn: true))
            } else if idx == 135 {
                memories.append(MemoryBookMemory(text: "Partner-only memory", isOwn: false))
            }
            return MemoryBookPhoto(id: "p-\(idx)", memories: memories)
        }
        let doc = MemoryBookDocument(title: "Big Trip", days: [MemoryBookDay(id: "d1", photos: photos)])

        let withPartnerCounts = MemoryBookPlan.photoCounts(doc, includePartner: true)
        let ownOnlyCounts = MemoryBookPlan.photoCounts(doc, includePartner: false)
        #expect(withPartnerCounts.withMemories == 6)
        #expect(withPartnerCounts.all == 140)
        #expect(ownOnlyCounts.withMemories == 5)
        #expect(ownOnlyCounts.all == 140)

        let bounded = MemoryBookPlan.bounded(doc, maxPhotos: MemoryBookPlan.iOSMaxPhotos)
        #expect(bounded.document.photos.count == MemoryBookPlan.iOSMaxPhotos)
        #expect(bounded.omittedPhotos == 20)
        let keptIDs = Set(bounded.document.photos.map(\.id))
        for idx in 130...135 {
            #expect(keptIDs.contains("p-\(idx)"))
        }
    }
}
