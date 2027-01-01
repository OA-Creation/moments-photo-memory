@testable import MomentsCore
import SwiftUI
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

/// The system's own field, with letters that an input method is still
/// composing, as Pinyin does: what it shows is what is kept. Built for both
/// apps. The rules themselves are in `FriendWritingModelTests` (MomentsCore).
@MainActor
final class FriendWordsFieldTests: XCTestCase {
    private struct Page: View {
        let editor: FriendWordsEditor
        /// Words above it, so that it begins below what can be seen.
        let above: CGFloat
        @FocusState private var isFocused: Bool

        var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: above)
                    FriendWordsField(editor: editor, isFocused: $isFocused, minHeight: 140, radius: 8).frame(maxHeight: 140).padding(20)
                }
            }
        }
    }

    /// Never put in front of anything.
    #if os(iOS)
    private var window: UIWindow!

    private func put(_ editor: FriendWordsEditor, above: CGFloat) {
        window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 500)
        window.rootViewController = UIHostingController(rootView: Page(editor: editor, above: above))
        window.isHidden = false
        window.layoutIfNeeded()
    }

    private func root() -> UIView { window }
    private func compose(_ letters: String, in field: FriendWordsSystemField) {
        field.setMarkedText(letters, selectedRange: NSRange(location: letters.utf16.count, length: 0))
    }
    private func isComposing(_ field: FriendWordsSystemField) -> Bool { field.markedTextRange != nil }
    private func text(_ field: FriendWordsSystemField) -> String { field.text }
    #else
    private var window: NSWindow!

    private func put(_ editor: FriendWordsEditor, above: CGFloat) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Page(editor: editor, above: above))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func root() -> NSView { window.contentView ?? NSView() }
    private func compose(_ letters: String, in field: FriendWordsSystemField) {
        field.setMarkedText(
            letters, selectedRange: NSRange(location: letters.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }
    private func isComposing(_ field: FriendWordsSystemField) -> Bool { field.hasMarkedText() }
    private func text(_ field: FriendWordsSystemField) -> String { field.string }
    #endif

    override func tearDown() async throws { window = nil }

    private func find(in view: FriendWordsBaseView) -> FriendWordsSystemField? {
        if let field = view as? FriendWordsSystemField { return field }
        return view.subviews.lazy.compactMap { self.find(in: $0) }.first
    }

    private func wait(until what: String, _ isSo: () -> Bool) async throws {
        for _ in 0..<200 where !isSo() { try await Task.sleep(for: .milliseconds(25)) }
        // Asked before, not inside the assertion.
        let isThere: Bool = isSo()
        if !isThere { XCTFail("Not in 5 seconds: \(what). The fields show \(all(in: root()).map { text($0) })") }
    }

    /// The page of the made-up chapter, with a field open at its start.
    private func open(above: CGFloat = 0) async throws -> (writing: FriendWritingModel, editor: FriendWordsEditor, field: FriendWordsSystemField) {
        let zone: FriendChapterZone = try XCTUnwrap(FriendChapterZone(
            zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: "_demo", database: .sharedDatabase
        ))
        let demo = FriendReadingDemo("whole", zone: zone, end: FriendEndDemo(nil))
        let card = FriendShelfCard(zone: zone, title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false)
        let model = FriendReadingModel(card: card, tools: demo.tools)
        addTeardownBlock { @MainActor in withExtendedLifetime((demo, model)) {} }
        await model.refresh()
        let writing: FriendWritingModel = try XCTUnwrap(model.writing)
        XCTAssertNotNil(model.page, "The made-up chapter wasn't read")
        try await wait(until: "this person may write in the chapter") { writing.mayWrite }
        try await wait(until: "nothing else is going on in the chapter") { !writing.isWorking }
        writing.write(at: nil)
        let editor: FriendWordsEditor = try XCTUnwrap(writing.editor)
        put(editor, above: above)
        try await wait(until: "the field is there") { find(in: root()) != nil }
        let field: FriendWordsSystemField = try XCTUnwrap(find(in: root()))
        #if os(iOS)
        _ = field.becomeFirstResponder()
        #else
        window.makeFirstResponder(field)
        #endif
        // The probe looks for the field on the next turn.
        try await Task.sleep(for: .milliseconds(100))
        return (writing, editor, field)
    }

    func testLettersBeingComposedAreKeptWhenTheFieldCloses() async throws {
        let (writing, editor, field) = try await open()
        for letters in ["n", "ni", "nih", "nihao"] { compose(letters, in: field) }
        XCTAssertTrue(isComposing(field), "This test needs a field that composes")
        XCTAssertEqual(editor.words, "nihao")
        writing.closeEditor()
        XCTAssertEqual(text(field), "nihao")
        // What it may do late.
        compose("", in: field)
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    func testLettersAfterWordsAreKeptAfterAPause() async throws {
        let (writing, editor, field) = try await open()
        field.insertText("Hello ")
        try await Task.sleep(for: .milliseconds(100))
        compose("ni hao", in: field)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(editor.words, text(field))
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "Hello ni hao")
    }

    /// Beside a photo with many words the field begins further down.
    func testLettersAreKeptInAFieldThatBeganOutOfSight() async throws {
        let (writing, editor, field) = try await open(above: 2_000)
        compose("nihao", in: field)
        XCTAssertEqual(editor.words, "nihao")
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    /// The system's grey words and results of sums come as marked text, too,
    /// and would be sent.
    func testTheSystemPredictsNothingInThisField() async throws {
        let (_, _, field) = try await open()
        XCTAssertEqual(field.inlinePredictionType, .no)
        XCTAssertEqual(field.mathExpressionCompletionType, .no)
    }

    /// The field is taken off the screen first, and is asked too late.
    func testLettersAreKeptWhenTheFieldGoesFirst() async throws {
        let (writing, _, field) = try await open()
        compose("nihao", in: field)
        #if os(iOS)
        window.rootViewController = nil
        #else
        window.contentView = nil
        #endif
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    // MARK: As a person types, with SwiftUI's own updates in between

    private func composeSlowly(_ letters: String, in field: FriendWordsSystemField) async throws {
        for end in 1 ... letters.count {
            compose(String(letters.prefix(end)), in: field)
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    /// Nobody closes anything: does the field itself keep what it showed?
    func testTheFieldKeepsTheLettersWhenComposingEnds() async throws {
        let (_, editor, field) = try await open()
        try await composeSlowly("nihao", in: field)
        XCTAssertEqual(text(field), "nihao", "While composing")
        field.unmarkText()
        XCTAssertEqual(text(field), "nihao", "Right after")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(text(field), "nihao", "Later")
        XCTAssertEqual(editor.words, "nihao")
    }

    func testLettersTypedSlowlyAreKeptWhenTheFieldCloses() async throws {
        let (writing, _, field) = try await open()
        try await composeSlowly("nihao", in: field)
        writing.closeEditor()
        try await Task.sleep(for: .milliseconds(400))
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    /// All of them reach the chapter, or none.
    func testLettersTypedSlowlyAreSentWhole() async throws {
        let (writing, editor, field) = try await open()
        try await composeSlowly("nihao", in: field)
        let sending: Task<Void, Never>? = editor.send()
        XCTAssertNotNil(sending)
        await sending?.value
        XCTAssertTrue(editor.isDone, "The field stays open: \(editor.stage)")
        let mine: [String] = writing.page?.reading?.entries.filter { $0.writer == "_me" }.map(\.text) ?? []
        XCTAssertTrue(mine.contains("nihao"), "\(mine)")
    }

    // MARK: What comes after a click

    /// Traced on macOS 27: when the composing ends while a button is being
    /// heard, SwiftUI puts back what its binding had. It does so only inside a
    /// real click, so this plays its part. The proof is by hand, with a real
    /// input method.
    private func takesBack(_ binding: String, in field: FriendWordsSystemField) {
        field.unmarkText()
        #if os(iOS)
        field.text = binding
        #else
        field.string = binding
        #endif
    }

    func testNothingAfterTheClickShortensWhatWasShown() async throws {
        for (words, letters) in [("", "nihao"), ("ni", "hao")] {
            let (writing, editor, field) = try await open()
            if !words.isEmpty { field.insertText(words) }
            try await composeSlowly(letters, in: field)
            XCTAssertEqual(editor.words, "nihao")
            writing.closeEditor()
            takesBack(words, in: field)
            try await Task.sleep(for: .milliseconds(300))
            writing.write(at: nil)
            XCTAssertEqual(writing.editor?.text, "nihao", "After \"\(words)\"")
        }
    }

    func testNothingAfterTheClickShortensWhatIsSent() async throws {
        let (writing, editor, field) = try await open()
        field.insertText("ni")
        try await composeSlowly("hao", in: field)
        let sending: Task<Void, Never>? = editor.send()
        XCTAssertNotNil(sending)
        takesBack("ni", in: field)
        await sending?.value
        XCTAssertTrue(editor.isDone, "The field stays open: \(editor.stage)")
        let mine: [String] = writing.page?.reading?.entries.filter { $0.writer == "_me" }.map(\.text) ?? []
        XCTAssertTrue(mine.contains("nihao"), "\(mine)")
    }

    // MARK: Drawn again, with nobody pressing a button

    /// SwiftUI puts its binding's text into the field each time it draws it,
    /// marked letters or not. Here right after the focus went.
    func testLettersStayWhenTheFieldIsDrawnAgain() async throws {
        let (writing, editor, field) = try await open()
        field.insertText("ni")
        try await composeSlowly("hao", in: field)
        leaveTheField(field)
        for above in [CGFloat(10), 20] {
            draw(Page(editor: editor, above: above))
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual([text(field), editor.words], ["nihao", "nihao"])
        writing.closeEditor()
        writing.write(at: nil)
        XCTAssertEqual(writing.editor?.text, "nihao")
    }

    private func leaveTheField(_ field: FriendWordsSystemField) {
        #if os(iOS)
        _ = field.resignFirstResponder()
        #else
        window.makeFirstResponder(nil)
        #endif
    }

    private func draw<Content: View>(_ page: Content) {
        #if os(iOS)
        if let host = window.rootViewController as? UIHostingController<Content> { host.rootView = page } else {
            window.rootViewController = UIHostingController(rootView: page)
        }
        window.layoutIfNeeded()
        #else
        if let host = window.contentView as? NSHostingView<Content> { host.rootView = page } else { window.contentView = NSHostingView(rootView: page) }
        window.contentView?.layoutSubtreeIfNeeded()
        #endif
    }

    #if os(macOS)
    /// The field beside an open photo, as `FriendPhotoSheet` shows it.
    private struct Beside: View {
        let writing: FriendWritingModel
        let photo: FriendPhotoID
        @FocusState private var isFocused: Bool

        var body: some View { FriendWordsInlineField(writing: writing, photo: photo, starter: nil, isFocused: $isFocused).id(photo) }
    }

    /// Goes red with the editor from before the repair, but earlier than at the
    /// lost letters: the system's field throws at the next composed letter. The
    /// loss itself is proven by `testLettersStayWhenTheFieldIsDrawnAgain` and
    /// by hand with real Pinyin. Not async, as that exception ends the whole
    /// run in an async test.
    func testLettersStayWhenTheNextPhotoComes() throws {
        var opened: Result<FriendWritingModel, any Error>?
        Task { @MainActor in
            do { opened = .success(try await open().writing) } catch { opened = .failure(error) }
        }
        for _ in 0..<600 where opened == nil { turn(25) }
        let writing: FriendWritingModel = try XCTUnwrap(opened, "The chapter didn't open").get()
        writing.closeEditor()
        let photos: [FriendPhotoID] = writing.page?.page?.pictures.compactMap(\.photo) ?? []
        guard photos.count > 1 else { return XCTFail("The made-up chapter needs two photos") }
        draw(Beside(writing: writing, photo: photos[0]))
        for _ in 0..<80 where find(in: root()) == nil { turn(25) }
        let field: FriendWordsSystemField = try XCTUnwrap(find(in: root()))
        window.makeFirstResponder(field)
        turn(100)
        field.insertText("ni")
        for letters in ["h", "ha", "hao"] {
            compose(letters, in: field)
            turn(120)
        }
        XCTAssertEqual(text(field), "nihao")
        leaveTheField(field)
        turn(100)
        draw(Beside(writing: writing, photo: photos[1]))
        XCTAssertEqual(texts(as: [""], without: field), [""], "The next photo")
        draw(Beside(writing: writing, photo: photos[0]))
        XCTAssertEqual(texts(as: ["nihao"], without: field), ["nihao"], "Back at the first photo")
    }

    /// The app goes on for a moment.
    private func turn(_ milliseconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: milliseconds / 1000)) }

    /// What the fields show as soon as it is `wanted`, or after 2 seconds, once
    /// the field that was there before is gone.
    private func texts(as wanted: [String], without old: FriendWordsSystemField) -> [String] {
        var shown: [String] = []
        var isOldThere = true
        for _ in 0..<80 {
            let fields: [FriendWordsSystemField] = all(in: root())
            shown = fields.map { text($0) }
            isOldThere = fields.contains { $0 === old }
            if shown == wanted, !isOldThere { return shown }
            turn(25)
        }
        return isOldThere ? shown + ["the old field is still there"] : shown
    }
    #endif

    // MARK: Only its own field

    private struct Two: View {
        let first: FriendWordsEditor
        /// Comes later, at the same place.
        let second: FriendWordsEditor?
        @FocusState private var isFocused: Bool

        var body: some View {
            ZStack {
                FriendWordsField(editor: first, isFocused: $isFocused, minHeight: 140, radius: 8)
                if let second { FriendWordsField(editor: second, isFocused: $isFocused, minHeight: 140, radius: 8) }
            }
            .frame(maxHeight: 140)
        }
    }

    private func all(in view: FriendWordsBaseView) -> [FriendWordsSystemField] {
        if let field = view as? FriendWordsSystemField { return [field] }
        return view.subviews.flatMap { all(in: $0) }
    }

    /// The field of the words before may still be there, with letters being
    /// composed. The next words must not begin with them.
    func testAFieldNeverReadsTheOneBeforeIt() async throws {
        let (writing, _, _) = try await open()
        writing.closeEditor()
        let photos: [FriendPhotoID] = writing.page?.page?.pictures.compactMap(\.photo) ?? []
        XCTAssertGreaterThan(photos.count, 1)
        let first: FriendWordsEditor = writing.newWords(at: photos[0]), second: FriendWordsEditor = writing.newWords(at: photos[1])
        draw(Two(first: first, second: nil))
        try await wait(until: "the first field is there") { all(in: root()).count == 1 }
        let one: FriendWordsSystemField = try XCTUnwrap(all(in: root()).first)
        try await Task.sleep(for: .milliseconds(100))
        compose("nihao", in: one)
        XCTAssertEqual(first.words, "nihao")
        draw(Two(first: first, second: second))
        try await wait(until: "the second field is there") { all(in: root()).count == 2 }
        let two: FriendWordsSystemField = try XCTUnwrap(all(in: root()).first { $0 !== one })
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(second.words, "")
        compose("nihaoma", in: one)
        compose("zai", in: two)
        XCTAssertEqual([first.words, second.words], ["nihaoma", "zai"])
    }
}
