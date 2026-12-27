/// Enforces at most one banner at a time on the Chapters shelf, on each
/// chapter card, and at the top of a chapter detail page.
enum ChapterBannerQueue {
    enum ShelfBannerSlot: Equatable {
        case newPlace
        case judgeProgress
        case judgeMiss
        case chapterQuestions
        case shareSuggestion
    }

    enum DetailBannerSlot: Equatable {
        case filmProgress
        case kindCheck
        case freshPrompt
    }

    enum CardOfferSlot: Equatable {
        case joinOffer
        case newPhotoOffer
    }

    static func shelfBanner(
        hasNewPlace: Bool,
        isJudgeRunning: Bool,
        hasJudgeMisses: Bool,
        hasChapterQuestions: Bool,
        hasShareSuggestion: Bool = false
    ) -> ShelfBannerSlot? {
        if hasNewPlace { return .newPlace }
        if isJudgeRunning { return .judgeProgress }
        if hasJudgeMisses { return .judgeMiss }
        if hasChapterQuestions { return .chapterQuestions }
        if hasShareSuggestion { return .shareSuggestion }
        return nil
    }

    static func detailBanner(
        hasFilmBanner: Bool,
        showsKindCheck: Bool,
        showsFreshPrompt: Bool
    ) -> DetailBannerSlot? {
        if hasFilmBanner { return .filmProgress }
        if showsKindCheck { return .kindCheck }
        if showsFreshPrompt { return .freshPrompt }
        return nil
    }

    static func cardOffer(
        hasJoinOffer: Bool,
        hasNewPhotoOffer: Bool
    ) -> CardOfferSlot? {
        if hasJoinOffer { return .joinOffer }
        if hasNewPhotoOffer { return .newPhotoOffer }
        return nil
    }
}
