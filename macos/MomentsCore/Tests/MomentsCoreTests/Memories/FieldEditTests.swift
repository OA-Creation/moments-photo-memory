import MomentsCore
import Testing

@Suite("Leaving a field that was opened on a saved text")
struct FieldEditTests {
    private func outcome(opened: String = "Synthetic line", typed: String, stored: String?) -> FieldEdit.Outcome {
        FieldEdit.outcome(opened: opened, typed: typed, stored: stored)
    }

    @Test("Nothing typed writes nothing, whatever the library says by now")
    func nothingTyped() {
        #expect(outcome(typed: "Synthetic line", stored: "Synthetic line") == .nothing)
        #expect(outcome(typed: "Synthetic line", stored: "Changed on the other device") == .nothing)
        #expect(outcome(typed: " Synthetic line\n", stored: "Changed on the other device") == .nothing)
        #expect(outcome(typed: "Synthetic line", stored: nil) == .nothing)
        #expect(!FieldEdit.wasTyped(opened: "Harbor ", typed: " Harbor"))
    }

    @Test("Typed words replace the text they were typed over")
    func typed() {
        #expect(outcome(typed: "New words", stored: "Synthetic line") == .replace(keepingStored: false))
        #expect(outcome(typed: "New words", stored: " Synthetic line ") == .replace(keepingStored: false))
        #expect(FieldEdit.wasTyped(opened: "Harbor", typed: "Pier"))
    }

    @Test("Words that came from elsewhere meanwhile are kept as well")
    func changedElsewhere() {
        #expect(outcome(typed: "New words", stored: "Changed on the other device") == .replace(keepingStored: true))
        #expect(outcome(typed: "Same words", stored: "Same words") == .nothing)
        #expect(outcome(typed: "New words", stored: " ") == .replace(keepingStored: false), "An empty text needs no keeping")
    }

    @Test("Emptying takes away only the text the field showed")
    func emptied() {
        #expect(outcome(typed: " \n", stored: "Synthetic line") == .remove)
        #expect(outcome(typed: "", stored: "Changed on the other device") == .nothing)
        #expect(outcome(typed: "", stored: nil) == .nothing)
    }

    @Test("Words typed into a text that is gone become a new one")
    func gone() {
        #expect(outcome(typed: "New words", stored: nil) == .add)
    }
}
