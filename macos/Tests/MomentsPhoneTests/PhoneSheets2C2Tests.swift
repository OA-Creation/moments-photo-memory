import XCTest
@testable import MomentsPhone

/// Unit tests for Batch 4 line 2-C PR C2:
/// - Product #14 (`RecentWriteClosePolicy`): unsaved-text close confirmation
///   decision logic for "Write about this day…" and local-photo writing sheets.
/// - Product #46 (`ChapterRenamePolicy`): native alert rename validation.
final class PhoneSheets2C2Tests: XCTestCase {
    // MARK: - Product #14: RecentWriteClosePolicy

    func testEmptyUnchangedDraftDismissesImmediatelyAndCannotCommit() {
        XCTAssertFalse(RecentWriteClosePolicy.hasUnsavedChanges(draft: "", initial: ""))
        XCTAssertFalse(RecentWriteClosePolicy.hasUnsavedChanges(draft: "   \n\t ", initial: ""))
        XCTAssertFalse(RecentWriteClosePolicy.canCommit(draft: "   ", initial: ""))
        XCTAssertEqual(RecentWriteClosePolicy.closeAction(draft: "", initial: ""), .dismissImmediately)
        XCTAssertEqual(RecentWriteClosePolicy.closeAction(draft: "  \n ", initial: ""), .dismissImmediately)
    }

    func testNewUnsavedTextAsksConfirmationAndEnablesCommit() {
        XCTAssertTrue(RecentWriteClosePolicy.hasUnsavedChanges(draft: "Warm evening walk.", initial: ""))
        XCTAssertTrue(RecentWriteClosePolicy.canCommit(draft: "Warm evening walk.", initial: ""))
        XCTAssertEqual(
            RecentWriteClosePolicy.closeAction(draft: "Warm evening walk.", initial: ""),
            .askConfirmation
        )
        XCTAssertTrue(RecentWriteClosePolicy.shouldPlaySentFeedback(draft: "Warm evening walk.", initial: ""))
    }

    func testExistingMemoryUnchangedOrWhitespaceOnlyChangeDismissesImmediately() {
        XCTAssertFalse(RecentWriteClosePolicy.hasUnsavedChanges(draft: "Harbor light", initial: "Harbor light"))
        XCTAssertFalse(RecentWriteClosePolicy.hasUnsavedChanges(draft: "  Harbor light \n", initial: "Harbor light"))
        XCTAssertFalse(RecentWriteClosePolicy.canCommit(draft: "  Harbor light ", initial: "Harbor light"))
        XCTAssertEqual(
            RecentWriteClosePolicy.closeAction(draft: "  Harbor light ", initial: "Harbor light"),
            .dismissImmediately
        )
    }

    func testEditingOrClearingExistingMemoryAsksConfirmation() {
        XCTAssertEqual(
            RecentWriteClosePolicy.closeAction(draft: "Harbor light at sunset", initial: "Harbor light"),
            .askConfirmation
        )
        XCTAssertTrue(RecentWriteClosePolicy.canCommit(draft: "Harbor light at sunset", initial: "Harbor light"))
        XCTAssertTrue(RecentWriteClosePolicy.shouldPlaySentFeedback(draft: "Harbor light at sunset", initial: "Harbor light"))

        // Clearing an existing memory is also a change from initialText so
        // tapping Close asks instead of silently reverting or deleting.
        XCTAssertEqual(
            RecentWriteClosePolicy.closeAction(draft: "", initial: "Harbor light"),
            .askConfirmation
        )
        XCTAssertTrue(RecentWriteClosePolicy.canCommit(draft: "", initial: "Harbor light"))
        XCTAssertFalse(RecentWriteClosePolicy.shouldPlaySentFeedback(draft: "", initial: "Harbor light"))
    }

    func testBackgroundFlushOnlyRunsForUnfinishedNonEmptyChanges() {
        XCTAssertTrue(
            RecentWriteClosePolicy.shouldFlushOnBackground(
                draft: "Coffee by the sea",
                initial: "",
                didExplicitlyFinish: false
            )
        )
        XCTAssertFalse(
            RecentWriteClosePolicy.shouldFlushOnBackground(
                draft: "Coffee by the sea",
                initial: "",
                didExplicitlyFinish: true
            )
        )
        XCTAssertFalse(
            RecentWriteClosePolicy.shouldFlushOnBackground(
                draft: "   ",
                initial: "Old note",
                didExplicitlyFinish: false
            )
        )
        XCTAssertFalse(
            RecentWriteClosePolicy.shouldFlushOnBackground(
                draft: "Old note",
                initial: "Old note",
                didExplicitlyFinish: false
            )
        )
    }

    // MARK: - Product #46: ChapterRenamePolicy

    func testChapterRenamePolicyRejectsBlankAndUnchangedNames() {
        XCTAssertFalse(ChapterRenamePolicy.canSave(draft: "", original: "Kyoto"))
        XCTAssertFalse(ChapterRenamePolicy.canSave(draft: "   \n ", original: "Kyoto"))
        XCTAssertFalse(ChapterRenamePolicy.canSave(draft: "Kyoto", original: "Kyoto"))
        XCTAssertFalse(ChapterRenamePolicy.canSave(draft: "  Kyoto  ", original: "Kyoto"))
    }

    func testChapterRenamePolicyAcceptsAndTrimsChangedNames() {
        XCTAssertTrue(ChapterRenamePolicy.canSave(draft: "  Autumn in Kyoto ", original: "Kyoto"))
        XCTAssertEqual(ChapterRenamePolicy.normalizedName("  Autumn in Kyoto \n"), "Autumn in Kyoto")
    }
}
