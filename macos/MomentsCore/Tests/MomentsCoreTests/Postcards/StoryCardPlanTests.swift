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
}
