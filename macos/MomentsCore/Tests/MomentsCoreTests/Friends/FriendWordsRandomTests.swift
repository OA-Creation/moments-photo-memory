import Foundation
import XCTest
@testable import MomentsCore

/// Random orders of everything that can happen to words somebody writes in a
/// chapter with friends, also while a request is on its way. Each word is
/// typed once in the whole walk, so it can be followed. After every step all
/// of them are in a draft, in something sent or set aside, unless the person
/// emptied them away; nothing stands in the chapter twice or went by itself;
/// all are seen that the person didn't set aside or delete, by a list the test
/// keeps itself; and nothing is deleted without a yes just before.
/// `FRIEND_WALKS` and `FRIEND_SEED` run more, or one again.
@MainActor
final class FriendWordsRandomTests: XCTestCase {
    func testNoWordIsLostHiddenOrAddedTwice() async throws {
        let environment = ProcessInfo.processInfo.environment
        let first = environment["FRIEND_SEED"].flatMap(UInt64.init) ?? 20_261_231
        let walks = environment["FRIEND_WALKS"].flatMap(UInt64.init) ?? 20
        var counts: [String: Int] = [:]
        for seed in first ..< first + walks {
            let walk = try await Walk(seed: seed)
            await walk.go(steps: 70)
            walk.end()
            counts.merge(walk.counts) { $0 + $1 }
            guard walk.failure == nil else {
                return XCTFail("Seed \(seed): \(walk.failure!)\n\(walk.log.suffix(40).joined(separator: "\n"))")
            }
        }
        // Many walks get everywhere; in a few, the rare places may be missing.
        guard walks >= 60 else { return }
        for name in Walk.places { XCTAssertGreaterThan(counts[name] ?? 0, 0, "Never: \(name)") }
    }
}

extension SeededRandom: RandomNumberGenerator {}

@MainActor
private final class Walk {
    typealias Sender = FriendSender<FriendTestCloud, FriendTestCloud>
    static let zoneName = "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE"
    static let places = [
        "typed", "late", "late in a closed field", "autosaved", "sent", "added", "compare", "full", "unanswered", "deleted", "crash while sending",
        "crash", "disk full", "account", "second page", "reopened", "emptied", "tried again", "checked", "seen", "back meanwhile", "called off",
        "deleted at last", "left the alert", "read under the alert", "network under the alert", "second page under the alert", "stays",
        "another deletion", "all words", "discarded", "gone on"
    ]
    private let me = "_anna", starter = "_starter"

    private var random: SeededRandom
    private var root: URL
    private let base: URL
    private let server: FriendTestServer
    private var cloud: FriendTestCloud
    private var memory = MyWritingMemory()
    private var sender: Sender!
    private var other: Sender!, host: Sender!
    private var photos: [FriendPhotoID] = []

    private var pages: [FriendReadingModel] = []
    private var fields: [FriendWordsEditor] = []
    /// Fields that closed: the system may still finish a word in them.
    private var closed: [FriendWordsEditor] = []
    private var isDiskFull = false
    private var isSending = false
    /// The disk as it was when the app was killed while a request was out.
    private var killed: URL?

    private var words = 0
    /// With words in them, and how often the person asked for one.
    private var requests: Int { sentBefore + Self.requests(cloud) }
    private var sentBefore = 0
    private var asked = 0
    /// Must be on this device, until the person takes them away.
    private var mustStay: Set<String> = []
    /// Typed in the last moment, or refused by the disk: a crash takes them.
    private var onlyInMemory: Set<String> = []
    /// Of a closed field, so that they may be in two pieces of writing.
    private var mayBeTwice: Set<String> = []

    /// By this test's own account, not the app's: what the person set aside or
    /// deleted, and what stood in the chapter once. All else must be seen.
    private var putAway: Set<String> = []
    private var wasThere: Set<String> = []
    /// Words whose deletion the person confirmed, with what the field held.
    private var confirmed: [String: Set<String>] = [:]
    /// How often a deletion went out, in the whole walk.
    private var deletions: Int { deletedBefore + Self.deletions(cloud) }
    private var deletedBefore = 0
    private var deletionsAllowed = 0
    /// The person said yes to one, and nothing after it.
    private var hasYes = false
    /// Each of them, and the page that owes the person an answer.
    private var yeses: [(name: String, page: FriendReadingModel)] = []
    /// What each entry said.
    private var said: [String: String] = [:]
    private var isChangedElsewhere = false

    private(set) var log: [String] = []
    private(set) var counts: [String: Int] = [:]
    private(set) var failure: String?

    init(seed: UInt64) async throws {
        random = SeededRandom(seed: seed)
        base = FileManager.default.temporaryDirectory.appendingPathComponent("FriendWords-\(UUID().uuidString)")
        root = base.appendingPathComponent("phone")
        server = FriendTestServer(owner: starter, members: [me])
        for person in [starter, me] {
            server.send(.init(sender: starter, saves: [
                .init(type: "Trip", name: FriendRecordName.writer(account: person, zoneName: Self.zoneName), tag: nil,
                      fields: ["name": .string(FriendWriting.admitted().stored)])
            ]))
        }
        cloud = FriendTestCloud(server, me: me)
        func device(_ person: String, _ name: String) -> Sender {
            let cloud = FriendTestCloud(server, me: person), folder = base.appendingPathComponent(name)
            return Sender(
                zone: Self.zone(person == starter), account: person,
                journal: FriendJournal(root: folder.appendingPathComponent("journal"), accountID: person, disk: Self.quickDisk),
                writing: MyWriting(root: folder.appendingPathComponent("words"), accountID: person, disk: Self.quickDisk, memory: MyWritingMemory()),
                source: cloud, sink: cloud
            )
        }
        other = device(me, "mac")
        host = device(starter, "starter")
        startApp()
        for _ in 0 ..< 2 { try await addPhoto() }
    }

    private static func zone(_ isStarter: Bool) -> FriendChapterZone {
        FriendChapterZone(zoneName: zoneName, zoneOwnerName: "_starter", database: isStarter ? .privateDatabase : .sharedDatabase)!
    }

    func end() { try? FileManager.default.removeItem(at: base) }

    // MARK: The app

    /// As the real one, without waiting for the drive.
    private static let quickDisk: MyWritingDisk = {
        var disk = MyWritingDisk.live
        disk.write = { data, file in
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        return disk
    }()

    private static func requests(_ cloud: FriendTestCloud) -> Int { cloud.sent.count { $0.contains { $0.type == "Memory" } } }

    private static func deletions(_ cloud: FriendTestCloud) -> Int { cloud.sent.count { $0.contains { $0.type == FriendTestCloud.deletion } } }

    private func startApp() {
        var disk = Self.quickDisk
        let write = disk.write
        disk.write = { [weak self] data, file in
            if MainActor.assumeIsolated({ self?.isDiskFull == true }) { throw CocoaError(.fileWriteOutOfSpace) }
            try write(data, file)
        }
        sentBefore += Self.requests(cloud)
        deletedBefore += Self.deletions(cloud)
        cloud = FriendTestCloud(server, me: me)
        sender = Sender(
            zone: Self.zone(false), account: me, journal: FriendJournal(root: root.appendingPathComponent("journal"), accountID: me, disk: Self.quickDisk),
            writing: MyWriting(root: root.appendingPathComponent("words"), accountID: me, disk: disk, memory: memory),
            source: cloud, sink: cloud
        )
    }

    private func openPage(resting: Bool = true) async {
        log.append("open a page, others \(pages.count)")
        let sender = sender!
        let page = FriendReadingModel(
            card: FriendShelfCard(zone: Self.zone(false), title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false),
            tools: FriendReadingTools(
                read: { try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
            )
        )
        pages.append(page)
        await page.refresh()
        if resting { await rest() }
    }

    private func rest() async {
        for _ in 0 ..< 20000 where pages.contains(where: { $0.writing?.isWorking == true }) { await Task.yield() }
        if pages.contains(where: { $0.writing?.isWorking == true }) { fail("The work never ends") }
        gather()
    }

    private func gather() {
        for page in pages {
            if let editor = page.writing?.editor, !fields.contains(where: { $0 === editor }) { fields.append(editor) }
        }
        closed += fields.filter(\.isDone)
        fields.removeAll(where: \.isDone)
    }

    private func closePage(_ index: Int, forgetting: Bool = false) {
        log.append("close a page")
        pages.remove(at: index).close(forgetting: forgetting)
        saved()
        gather()
    }

    /// The app that was ended can't write into this one any more.
    private func copyOfTheDisk() -> URL {
        let files = base.appendingPathComponent("phone-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root, to: files)
        } catch { fail("\(error)") }
        return files
    }

    /// Nothing of the app is left but its files.
    private func startAgain(from files: URL) {
        (pages, fields, closed) = ([], [], [])
        root = files
        memory = MyWritingMemory()
        mustStay.subtract(onlyInMemory)
        onlyInMemory = []
        startApp()
    }

    // MARK: What must hold

    private func fail(_ text: String) { if failure == nil { failure = text } }
    private func note(_ name: String) { counts[name, default: 0] += 1 }
    private static func split(_ text: String) -> Set<String> { Set(text.split(separator: " ").map(String.init)) }
    private func pick<Value>(_ values: [Value]) -> Value? { values.randomElement(using: &random) }
    private func chance(_ percent: Int) -> Bool { Int.random(in: 0 ..< 100, using: &random) < percent }

    /// A moment at which everything typed goes to the disk.
    private func saved() { if !isDiskFull { onlyInMemory = [] } }

    private static func texts(_ writing: MyWriting) throws -> Set<String> {
        try writing.contents().entries.reduce(into: []) { found, entry in
            for text in entry.submissions.map(\.text) + [entry.draft?.text].compactMap({ $0 }) { found.formUnion(split(text)) }
        }
    }

    static func list(_ writing: MyWriting) -> String {
        ((try? writing.contents().entries) ?? []).map { entry in
            "\(entry.id.prefix(4)): " + entry.submissions.map { "\($0.text) \($0.outcome) \($0.isSetAside == true ? "aside" : "") \($0.record?.suffix(4) ?? "-")" }.joined(separator: ", ")
                + (entry.draft.map { " / draft \($0.text) on \($0.record?.suffix(4) ?? "-") was \($0.replacing ?? "-") \($0.follows == nil ? "" : "follows")" } ?? "")
        }.joined(separator: "; ")
    }

    private var onServer: [(name: String, text: String)] {
        server.contents.values.filter { $0.record.type == "Memory" && $0.record.creator == me }
            .map { ($0.record.name, $0.record.fields["text"]?.stringValue ?? "") }
    }

    /// Whatever stands in the chapter now.
    private func look() { for (_, text) in onServer { wasThere.formUnion(Self.split(text)) } }

    /// What went by the person's own wish has a copy here.
    private func checkCopies() {
        let now = Dictionary(uniqueKeysWithValues: onServer.map { ($0.name, $0.text) })
        for (name, typed) in confirmed where now[name] == nil {
            confirmed[name] = nil
            // Only now: until then it must be seen.
            putAway.formUnion(typed)
            guard !isChangedElsewhere, let text = said[name] else { continue }
            note("deleted")
            mustStay.formUnion(Self.split(text).filter { $0.hasPrefix("mac") })
        }
        said = now
        isChangedElsewhere = false
    }

    private func check(files: URL? = nil, _ when: String) {
        look()
        checkCopies()
        do {
            let here = try Self.texts(MyWriting(root: root.appendingPathComponent("words"), accountID: me, memory: memory))
            let lost = mustStay.subtracting(here)
            if !lost.isEmpty { fail("\(when): lost \(lost.sorted())") }
            if ProcessInfo.processInfo.environment["FRIEND_LOG"] != nil { log.append("    now \(Self.list(sender.writing)) | \(onServer.map { "\($0.name.suffix(4)): \($0.text)" })") }
            // If the app ended right now.
            let onDisk = try Self.texts(MyWriting(root: root.appendingPathComponent("words"), accountID: me, memory: MyWritingMemory()))
            let unsaved = mustStay.subtracting(onDisk).subtracting(onlyInMemory)
            if !unsaved.isEmpty { fail("\(when): not on the disk \(unsaved.sorted())") }
        } catch { fail("\(when): \(error)") }
        var seen: Set<String> = []
        for (_, text) in onServer {
            let twice = Self.split(text).intersection(seen).subtracting(mayBeTwice)
            if !twice.isEmpty { fail("\(when): in the chapter twice \(twice.sorted())") }
            seen.formUnion(Self.split(text))
        }
        let all = onServer.map(\.text)
        if Set(all).count != all.count { fail("\(when): the same words twice") }
    }

    /// What is being deleted just now can't be changed.
    private func checkPencils(_ page: FriendReadingModel) {
        guard hasYes else { return }
        for words in Self.words(on: page) where confirmed[words.id] != nil && page.writing?.mayEdit(words) == true {
            fail("Being deleted, and can be changed: \(words.text)")
        }
    }

    /// No page asks, and no request may have gone out: each offers to delete.
    private func checkUnlocked() {
        guard !pages.contains(where: { $0.writing?.trouble != nil }), (try? sender.notes().contains { $0.kind == .takeOut }) == false else { return }
        if pages.contains(where: { $0.page != nil && $0.writing?.mayDelete == false }) { fail("Deleting stays locked") }
    }

    /// Every open piece of writing is in a row, or in the field where one
    /// would look for it. Closes the sheet.
    private func checkSeen(_ page: FriendReadingModel) {
        guard let writing = page.writing, let shown = page.page else { return }
        checkPencils(page)
        writing.closeEditor()
        saved()
        gather()
        var seen = Set(writing.unsent.map(\.id) + fields.map(\.entryID))
        var texts = wasThere.union(putAway)
        for text in writing.unsent.map(\.text) + fields.map(\.text) { texts.formUnion(Self.split(text)) }
        func look(_ open: () -> Void) {
            open()
            if let editor = writing.editor {
                seen.insert(editor.entryID)
                texts.formUnion(Self.split(editor.text))
            }
            writing.closeEditor()
        }
        if writing.mayWrite {
            look { writing.write(at: nil) }
            for photo in shown.pictures.compactMap(\.photo) { look { writing.write(at: photo) } }
        }
        for words in Self.words(on: page) where writing.mayEdit(words) { look { writing.edit(words) } }
        for entry in (try? sender.writing.contents().entries) ?? [] where !seen.contains(entry.id) {
            if let draft = entry.openDraft, !draft.changesNothing { fail("Hidden: \(draft.text) in \(entry)\nrows \(writing.unsent)") }
            if entry.isOpenEnd { fail("Hidden: \(entry)\nrows \(writing.unsent)") }
        }
        let hidden = mustStay.subtracting(texts).filter { !$0.hasPrefix("mac") }
        if !hidden.isEmpty { fail("In no row, field or chapter: \(hidden.sorted()), rows \(writing.unsent.map(\.text))") }
        note("seen")
        gather()
    }

    private static func words(on page: FriendReadingModel) -> [FriendChapterPage.Words] {
        page.page.map { ($0.opening + $0.days.flatMap(\.photos).flatMap(\.words)).sorted { $0.text < $1.text } } ?? []
    }

    // MARK: Steps

    private func allIsWell() { (isDiskFull, server.isStorageFull, server.isReachable) = (false, false, true) }

    func go(steps: Int) async {
        await openPage()
        for _ in 0 ..< steps where failure == nil {
            let before = (requests, asked)
            deletionsAllowed = deletions
            await step()
            if requests != before.0, asked == before.1 { fail("\(log.last ?? ""): words went out by themselves") }
            if let files = killed {
                killed = nil
                server.isReachable = true
                startAgain(from: files)
                note("crash while sending")
            }
            await rest()
            if deletions != deletionsAllowed { fail("\(log.last ?? ""): deleted without a yes") }
            checkUnlocked()
            check(log.last ?? "")
            if failure == nil, chance(20), let page = pick(pages) { checkSeen(page) }
        }
        // All is well again, and the app starts anew.
        log.append("the end")
        allIsWell()
        sender.writing.save()
        saved()
        startAgain(from: copyOfTheDisk())
        await openPage()
        for words in pages[0].writing?.unsent ?? [] where words.state == .unanswered { await pages[0].writing?.check(words) }
        await rest()
        check("the end")
        if deletions != deletionsAllowed { fail("Deleted at the end") }
        if pages[0].writing?.mayDelete != true { fail("Deleting is locked at the end") }
        checkSeen(pages[0])
        for words in pages[0].writing?.unsent ?? [] { await pages[0].writing?.tryAgain(words) }
        await rest()
        check("after the last tries")
        await sendEverything(pages[0])
        check("after sending everything")
    }

    /// What waits in the fields, too.
    private func sendEverything(_ page: FriendReadingModel) async {
        guard let writing = page.writing else { return }
        writing.closeEditor()
        func send(_ open: () -> Void) async {
            open()
            gather()
            await writing.editor?.send()?.value
            await rest()
            if case .compare = writing.editor?.stage { writing.editor?.useMine() }
            await rest()
            writing.closeEditor()
        }
        for _ in 0 ..< 4 {
            await send { writing.write(at: nil) }
            for photo in photos { await send { writing.write(at: photo) } }
            for id in Self.words(on: page).map(\.id) {
                await send { if let words = Self.words(on: page).first(where: { $0.id == id }) { writing.edit(words) } }
            }
        }
    }

    private func step() async {
        if pages.isEmpty {
            note("reopened")
            return await openPage()
        }
        let page = pick(pages)!
        guard let writing = page.writing else { return }
        if isDiskFull || server.isStorageFull || !server.isReachable, chance(25) {
            log.append("all is well again")
            allIsWell()
        }
        switch Int.random(in: 0 ..< 100, using: &random) {
        case 0 ..< 18:
            if let field = pick(fields) { type(in: field) } else { await openField(page, writing) }
        case 22 ..< 34: await openField(page, writing)
        case 34 ..< 50: await send()
        case 50 ..< 53: autosave()
        case 53 ..< 57:
            guard let field = pick(fields) else { return }
            leave(field, writing: writing)
        case 57 ..< 60: empty(writing: writing)
        case 60 ..< 64:
            guard let words = pick(writing.unsent.sorted { $0.text < $1.text }) else { return }
            await onTheWay("again: \(words.text), \(words.state)") {
                if words.state == .unanswered {
                    self.note("checked")
                    await writing.check(words)
                } else {
                    self.note("tried again")
                    await writing.tryAgain(words)
                }
            }
        case 18 ..< 22, 64 ..< 70: await delete(page, writing)
        case 70 ..< 78: await elsewhere()
        case 78 ..< 82:
            isDiskFull.toggle()
            note("disk full")
            log.append("disk full \(isDiskFull)")
        case 82 ..< 85:
            server.isStorageFull.toggle()
            log.append("iCloud full \(server.isStorageFull)")
            guard server.isStorageFull else { return }
            await openField(page, writing)
            if let field = pick(fields) { type(in: field) }
            await send()
        case 85 ..< 88 where chance(50): await allWords(page)
        case 85 ..< 88: server.isReachable.toggle(); log.append("reachable \(server.isReachable)")
        case 88 ..< 91:
            log.append("read again")
            if chance(40), let entry = pick(onServer.sorted { $0.text < $1.text }) { cloud.unread = [entry.name] }
            await page.refresh()
            cloud.unread = []
            saved()
        case 91 ..< 93:
            closePage(pages.firstIndex { $0 === page }!)
        case 93 ..< 95:
            guard pages.count < 2 else { return }
            note("second page")
            await openPage()
        case 95 ..< 96:
            if chance(50) { return await allWords(page) }
            note("account")
            changeAccount()
        case 96 ..< 98:
            log.append("crash, without \(onlyInMemory.sorted())")
            note("crash")
            startAgain(from: copyOfTheDisk())
        default: late()
        }
    }

    /// "What I wrote": every word is there, and only what the person lets go
    /// of on it goes.
    private func allWords(_ page: FriendReadingModel) async {
        let shelf = FriendChaptersModel(), sender = sender!
        let card = page.card, isIn = chance(70)
        shelf.use(FriendChaptersTools(
            canAsk: false, read: { _ in FriendShelfRead(cards: isIn ? [card] : [], isWhole: true) }, requests: { [] }, forget: { _ in },
            open: { _ in .somethingElse }, accept: { _ in .somethingElse }, ask: { _ in .outdated }, picture: { _, _ in nil }
        ))
        await shelf.refresh()
        let model = MyWordsModel(tools: MyWordsTools(writing: sender.writing, journal: sender.journal, sender: { _ in sender }), shelf: shelf)
        defer { model.close() }
        note("all words")
        let rows = model.open + model.added + model.kept
        let hidden = mustStay.subtracting(rows.reduce(into: Set<String>()) { $0.formUnion(Self.split($1.text)) })
        if !hidden.isEmpty { fail("Not among all words: \(hidden.sorted())") }
        if chance(40), let row = pick(rows.filter { model.mayGoOn($0) }), page.writing?.editor == nil {
            log.append("go on with \"\(row.text)\", \(row.state)")
            page.goOn(with: row)
            gather()
            if let editor = page.writing?.editor {
                note("gone on")
                if editor.text != row.text { fail("Went on with \"\(editor.text)\" instead") }
                putAway.subtract(Self.split(row.text))
            }
            return
        }
        guard let row = pick(rows.filter { model.mayDiscard($0) }) else { return }
        log.append("discard \"\(row.text)\", \(row.state)")
        model.discard(row)
        if model.notice == .failed { return log.append("  refused") }
        note("discarded")
        guard let here = try? Self.texts(sender.writing) else { return fail("Can't be read") }
        if (model.open + model.kept).contains(where: { $0.id == row.id }) { fail("Still there: \(row.text)") }
        mustStay.subtract(Self.split(row.text).subtracting(here))
        onlyInMemory.formIntersection(mustStay)
        // What is left of them is in an older wording, which asks nothing.
        putAway.formUnion(Self.split(row.text))
    }

    private func owner(of field: FriendWordsEditor) -> FriendReadingModel? { pages.first { $0.writing?.editor === field } }

    private func autosave() {
        note("autosaved")
        sender.writing.save()
        saved()
    }

    private func type(in field: FriendWordsEditor) {
        // The field takes no keys then.
        guard field.stage == .writing else { return }
        words += 1
        let word = "w\(words)"
        log.append("type \(word) after \"\(field.text)\"")
        note("typed")
        mustStay.insert(word)
        onlyInMemory.insert(word)
        field.text += field.text.isEmpty ? word : " \(word)"
    }

    /// An input method finishes a word where nobody can type any more.
    private func late() {
        guard killed == nil else { return }
        let sending = fields.filter { $0.stage != .writing }
        guard let field = pick(chance(30) ? closed : sending) else { return }
        words += 1
        let word = "late\(words)"
        log.append("\(word) after \"\(field.text)\", done \(field.isDone)")
        note("late")
        // What the person emptied away or changed comes back with it.
        let kept = field.isDone ? Self.split(field.text).union([word]) : [word]
        if field.isDone { note("late in a closed field") }
        mustStay.formUnion(kept)
        putAway.subtract(kept)
        onlyInMemory.formUnion(kept)
        let piece = field.entryID
        field.text += field.text.isEmpty ? word : " \(word)"
        // Another field had gone on with the same words: now there are two.
        if field.entryID != piece { mayBeTwice.formUnion(Self.split(field.text)) }
        saved()
    }

    private func openField(_ page: FriendReadingModel, _ writing: FriendWritingModel) async {
        let photo = chance(25) ? nil : pick(photos.filter { photo in page.page?.pictures.contains { $0.photo == photo } == true })
        guard page.page != nil, writing.mayWrite else { return }
        if chance(25) {
            fields.append(writing.newWords(at: photo))
            log.append("field on the page: \"\(fields.last!.text)\"")
            return
        }
        guard writing.editor == nil else { return }
        let mine = Self.words(on: page).filter(writing.mayEdit)
        if chance(65), let words = pick(mine) {
            writing.edit(words)
        } else if chance(30), let words = pick(writing.unsent.sorted { $0.text < $1.text }) {
            writing.open(words)
        } else {
            writing.write(at: photo)
        }
        gather()
        if let editor = writing.editor { log.append("open \"\(editor.text)\", record \(editor.record ?? "-"), \(editor.stage)") }
    }

    private func leave(_ field: FriendWordsEditor, writing: FriendWritingModel) {
        log.append("close \"\(field.text)\"")
        if field === writing.editor { writing.closeEditor() } else { field.leave(stopsSending: chance(50)) }
        saved()
        gather()
    }

    private func empty(writing: FriendWritingModel) {
        guard let field = pick(fields.filter { $0.stage == .writing }) else { return }
        log.append("empty \"\(field.text)\"")
        note("emptied")
        mustStay.subtract(Self.split(field.text))
        onlyInMemory.subtract(Self.split(field.text))
        field.text = ""
        leave(field, writing: writing)
    }

    private func send() async {
        guard let field = pick(fields) else { return }
        switch field.stage {
        case .writing:
            if field.maySend { await onTheWay("send \"\(field.text)\"", savesFirst: true) { await field.send()?.value } }
        case .compare:
            note("compare")
            if chance(60) {
                await onTheWay("use mine: \"\(field.text)\"", savesFirst: true) { field.useMine() }
            } else {
                field.keepTheirs()
                if field.isDone { putAway.formUnion(Self.split(field.text)) }
            }
        case .full(let state):
            note("full")
            await onTheWay("full, \(state)", savesFirst: field.mayCheck || field.maySend) { if field.mayCheck { await field.check() } else { await field.send()?.value } }
        case .sending: return
        }
        if field.isDone { note("added") }
    }

    /// While it is on its way, anything may happen.
    private func onTheWay(_ name: String, savesFirst: Bool = false, _ work: () async -> Void) async {
        guard !isSending else { return }
        log.append(name)
        note("sent")
        asked += 1
        if savesFirst { saved() }
        isSending = true
        if chance(30) { cloud.deliveries = [pick([.answerLost, .never, .answerLost])!] + (chance(40) ? [.never] : []) }
        cloud.beforePage = { if self.chance(15) { self.late() } }
        cloud.beforeSend = { await self.meanwhile("before") }
        cloud.meanwhile = { await self.meanwhile("after") }
        await work()
        await rest()
        (cloud.beforeSend, cloud.meanwhile, cloud.beforePage, cloud.deliveries) = ({}, {}, {}, [])
        isSending = false
        if pages.contains(where: { $0.writing?.unsent.contains { $0.state == .unanswered } == true }) { note("unanswered") }
    }

    private func meanwhile(_ when: String) async {
        guard killed == nil, chance(45) else { return }
        log.append("  \(when) the request:")
        if hasYes, chance(40) { return deleteAnother() }
        look()
        switch Int.random(in: 0 ..< 14, using: &random) {
        case 0 ..< 5: late()
        case 5: autosave()
        case 6:
            if let page = pick(pages), let writing = page.writing, let field = pick(fields) { leave(field, writing: writing) }
        case 7: if !pages.isEmpty { closePage(0) }
        case 12, 13:
            // Back again before it is over, and on with the same words.
            while !pages.isEmpty { closePage(0) }
            await openPage(resting: false)
            note("back meanwhile")
            checkPencils(pages[0])
            if let writing = pages[0].writing, let words = pick(Self.words(on: pages[0]).filter(writing.mayEdit)) {
                writing.edit(words)
                gather()
                if let field = pick(fields) { type(in: field) }
            }
        case 8: await elsewhere()
        case 9: isDiskFull.toggle(); log.append("  disk full \(isDiskFull)")
        case 10: changeAccount()
        default:
            // Nothing of this app reaches iCloud from here on.
            log.append("  killed, without \(onlyInMemory.sorted())")
            check("killed")
            killed = copyOfTheDisk()
            server.isReachable = false
        }
    }

    private func changeAccount() {
        log.append("another account, and back")
        sender.journal.close()
        sender.writing.close()
        while !pages.isEmpty { closePage(0, forgetting: true) }
        let old = cloud
        startApp()
        (cloud.beforeSend, cloud.meanwhile, cloud.beforePage) = (old.beforeSend, old.meanwhile, old.beforePage)
    }

    /// So that there is something to delete, and something else beside it.
    private func addOnTheMac(_ page: FriendReadingModel) async {
        guard server.isReachable, !server.isStorageFull else { return }
        words += 1
        log.append("on the Mac: new, mac\(words)")
        do {
            _ = try await other.post(
                FriendPost(photos: [], words: [.init(writingID: UUID().uuidString, text: "mac\(words)", target: photos.first.map { .newUnder($0) } ?? .newInChapter)]),
                seen: try await other.read()
            )
        } catch { log.append("  on the Mac: \(error)") }
        await page.refresh()
        await rest()
    }

    private func delete(_ page: FriendReadingModel, _ writing: FriendWritingModel) async {
        for _ in onServer.count ..< max(2, onServer.count) { await addOnTheMac(page) }
        if let editor = writing.editor, editor.record == nil { leave(editor, writing: writing) }
        if writing.editor == nil, let words = pick(Self.words(on: page).filter(writing.mayEdit)) {
            writing.edit(words)
            gather()
        }
        guard let field = pick(fields.filter { $0.record != nil && $0.stage == .writing }), let name = field.record else { return }
        let text = onServer.first { $0.name == name }?.text ?? ""
        await onTheWay("delete \(name): \"\(text)\", mine \"\(field.text)\"") {
            // Now and then the words can't be had, or there is no network.
            if self.chance(30) { self.cloud.unread = [name] }
            if self.chance(30) { self.server.isReachable = false }
            await self.yes(name, typed: Self.split(field.text), on: self.owner(of: field) ?? page) {
                field.deleteFromChapter()
                return field.isDone
            }
            self.cloud.unread = []
            for _ in 0 ..< 3 {
                guard self.killed == nil, let page = self.pages.first(where: { $0.writing?.trouble?.name == name }) else { return }
                await self.underTheAlert()
                // Something else may have taken them out, or the page.
                guard self.killed == nil, let writing = page.writing, writing.trouble?.name == name else { return }
                if self.onServer.contains(where: { $0.name == name }) { self.note("stays") }
                if self.chance(45) {
                    self.note("called off")
                    self.log.append("  cancel")
                    writing.callOff(writing.trouble!)
                    await self.rest()
                    return
                }
                guard self.chance(60) else { return self.note("left the alert") }
                self.log.append("  try again")
                await self.yes(name, typed: Self.split(field.text), on: page) {
                    writing.takeOut(name)
                    return true
                }
                if !self.onServer.contains(where: { $0.name == name }) { self.note("deleted at last") }
            }
        }
    }

    /// The only time deletions may go out, one for each yes. Each of them
    /// works, or its page says that it didn't.
    private func yes(_ name: String, typed: Set<String>, on page: FriendReadingModel, _ say: () -> Bool) async {
        let before = deletions
        (hasYes, yeses) = (true, [])
        // Before anything of it runs.
        if say() { agreed(name, typed, page) }
        if chance(30) { deleteAnother() }
        await rest()
        hasYes = false
        for (name, page) in yeses where onServer.contains(where: { $0.name == name }) {
            // It didn't work, so all of it must be seen again.
            confirmed[name] = nil
            guard killed == nil, pages.contains(where: { $0 === page }), page.writing?.trouble?.name != name else { continue }
            fail("Not deleted, and nothing says so: \(name)")
        }
        if deletions > before + yeses.count { fail("\(yeses.count) yes, and deleted \(deletions - before) times") }
        deletionsAllowed += deletions - before
    }

    private func agreed(_ name: String, _ typed: Set<String>, _ page: FriendReadingModel) {
        confirmed[name] = typed
        yeses.append((name, page))
    }

    /// Before the first deletion is over, on any page: the same words or others.
    private func deleteAnother() {
        guard let page = pick(pages), let writing = page.writing else { return }
        if writing.editor == nil, let words = pick(Self.words(on: page).filter(writing.mayEdit)) {
            writing.edit(words)
            gather()
        }
        guard let field = writing.editor, field.stage == .writing, let name = field.record else { return }
        note("another deletion")
        field.deleteFromChapter()
        log.append("  and delete \(name), mine \"\(field.text)\", \(field.isDone)")
        if field.isDone { agreed(name, Self.split(field.text), page) }
        if field.isDone, !hasYes { fail("Another deletion while the alert asks") }
        gather()
    }

    /// The alert asks "Cancel" or "Try again", and life goes on.
    private func underTheAlert() async {
        for _ in 0 ..< Int.random(in: 0 ..< 4, using: &random) where killed == nil {
            switch Int.random(in: 0 ..< 5, using: &random) {
            case 4: deleteAnother()
            case 0:
                server.isReachable.toggle()
                log.append("  under the alert: reachable \(server.isReachable)")
                note("network under the alert")
            case 1:
                log.append("  under the alert: read")
                note("read under the alert")
                await pick(pages)?.refresh()
            case 2:
                guard pages.count < 2 else { continue }
                note("second page under the alert")
                await openPage()
            default: await elsewhere()
            }
            await rest()
            if deletions != deletionsAllowed { fail("Deleted while the alert asks") }
        }
    }

    /// The person's Mac changes words, or the starter takes something out.
    private func elsewhere() async {
        guard server.isReachable, !server.isStorageFull else { return }
        look()
        isChangedElsewhere = true
        do {
            if chance(75), let entry = pick(onServer.sorted { $0.text < $1.text }) {
                words += 1
                log.append("on the Mac: \(entry.name) is mac\(words)")
                _ = try await other.post(
                    FriendPost(photos: [], words: [.init(writingID: UUID().uuidString, text: "mac\(words)", target: .edit(entry.name))]),
                    seen: try await other.read()
                )
            } else if chance(60), let entry = pick(onServer.sorted { $0.text < $1.text }) {
                log.append("the starter takes out \(entry.name)")
                _ = try await host.takeOut([entry.name], seen: try await host.read())
            } else if let photo = pick(photos) {
                log.append("the starter takes out a photo")
                photos.removeAll { $0 == photo }
                _ = try await host.takeOut([photo.name], seen: try await host.read())
                try await addPhoto()
            }
        } catch { log.append("  elsewhere: \(error)") }
    }

    private func addPhoto() async throws {
        let seen = try await host.read()
        let id = FriendPhotoID.newGroup([.taken("20261129T101200")], period: seen.reading.writers[starter]!.period)[0]
        let picture = SyncAssetRef(sha256: "a", byteCount: 1, pixelWidth: 1, pixelHeight: 1)
        _ = try await host.post(FriendPost(photos: [.init(id: id, picture: picture)], words: []), seen: seen)
        photos.append(id)
    }
}
