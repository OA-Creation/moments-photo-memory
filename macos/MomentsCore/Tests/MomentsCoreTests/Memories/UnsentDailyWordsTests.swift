import MomentsCore
import Testing

@Suite struct UnsentDailyWordsTests {
    @Test func givesBackWordsOfAPhotoWithoutSavedWords() {
        #expect(UnsentDailyWords.draft(saved: "", unsent: [" Morning coffee \n"]) == "Morning coffee")
    }

    @Test func givesNothingBackWithoutUnsentWords() {
        #expect(UnsentDailyWords.draft(saved: "Saved", unsent: []) == nil)
        #expect(UnsentDailyWords.draft(saved: "Saved", unsent: ["  "]) == nil)
        #expect(UnsentDailyWords.draft(saved: "Saved, coffee", unsent: ["coffee"]) == nil)
    }

    @Test func keepsWordsSavedOnThePhotoMeanwhile() {
        #expect(UnsentDailyWords.draft(saved: "Saved", unsent: ["Unsent"]) == "Saved\nUnsent")
        #expect(UnsentDailyWords.draft(saved: "Coffee", unsent: ["Coffee by the window"]) == "Coffee by the window")
    }

    @Test func givesBackEveryUnsentSendOfOnePhotoOnce() {
        #expect(UnsentDailyWords.draft(saved: "", unsent: ["First", "Second", "First"]) == "First\nSecond")
    }
}
