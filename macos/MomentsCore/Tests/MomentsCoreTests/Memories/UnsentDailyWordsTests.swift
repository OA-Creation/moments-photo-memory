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

    @Test func keepsTheRecipientsTheWordsWereWrittenFor() {
        let friends: DailyRecipient = .circle(id: "friends")
        #expect(UnsentDailyWords.recipients(saved: "", unsent: [("Secret", [friends])]) == [friends])
        #expect(UnsentDailyWords.recipients(saved: "", unsent: [("One", [friends, .couple]), ("Two", [.couple, friends])]) == [friends, .couple])
        #expect(UnsentDailyWords.recipients(saved: "Coffee", unsent: [("Coffee by the window", [friends])]) == [friends])
    }

    @Test func leavesTheChoiceToThePersonWhenTheBoxHoldsOtherWords() {
        let friends: DailyRecipient = .circle(id: "friends")
        #expect(UnsentDailyWords.recipients(saved: "Secret", unsent: [("Secret", [friends])]) == [friends])
        #expect(UnsentDailyWords.recipients(saved: "Secret and more", unsent: [("Secret", [friends])]).isEmpty)
        #expect(UnsentDailyWords.recipients(saved: "", unsent: [("One", [friends]), ("Two", [.couple])]).isEmpty)
        #expect(UnsentDailyWords.recipients(saved: "In our chapter", unsent: [("Secret", [friends])]).isEmpty)

        // On a cold launch the default is the partner; the recipients of the
        // words replace it, and an empty choice opens the picker.
        let option = DailyRecipientOption(recipient: friends, name: "Friends", kind: .group)
        var state = DailyQuickSendState(hasPartnerShare: true, circles: [option], isColdLaunch: true)
        #expect(state.fanOutTargets == [.couple])
        state.setManualRecipients(UnsentDailyWords.recipients(saved: "", unsent: [("Secret", [friends])]))
        #expect(state.fanOutTargets == [friends])
        state.setManualRecipients([])
        #expect(state.requiresPickerBeforeSend)
    }
}
