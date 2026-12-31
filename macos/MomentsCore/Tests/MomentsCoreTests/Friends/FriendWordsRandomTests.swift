import Foundation
import XCTest
@testable import MomentsCore

/// Random orders of everything that can happen to words somebody writes in a
/// chapter with friends, also while a request is on its way. Each word is
/// typed once in the whole walk, so it can be followed. After every step all
/// of them are in a draft, in something sent or set aside, unless the person
/// emptied them away; nothing stands in the chapter twice; and in the end
/// every open piece of writing can be seen.
///
/// `FRIEND_WALKS` and `FRIEND_SEED` run more, or one again.
@MainActor
final class FriendWordsRandomTests: XCTestCase {
    func testNoWordIsLostHiddenOrAddedTwice() async throws {
        let environment = ProcessInfo.processInfo.environment
        let first = environment["FRIEND_SEED"].flatMap(UInt64.init) ?? 20_261_231
        let walks = environment["FRIEND_WALKS"].flatMap(UInt64.init) ?? 10
        var counts: [String: Int] = [:]
        for seed in first ..< first + walks {
            let walk = try await Walk(seed: seed)
            await walk.go(steps: 70)
            walk.end()
            if environment["FRIEND_LOG"] != nil { print(seed, walk.counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }) }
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
        "crash", "disk full", "account", "second page", "reopened", "emptied", "tried again", "checked", "seen in the end"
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
    /// Must be on this device, until the person takes them away.
    private var mustStay: Set<String> = []
    /// Typed in the last moment, or refused by the disk: a crash takes them.
    private var onlyInMemory: Set<String> = []
    /// Of a closed field, so that they may be in two pieces of writing.
    private var mayBeTwice: Set<String> = []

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
                journal: FriendJournal(root: folder.appendingPathComponent("journal"), accountID: person),
                writing: MyWriting(root: folder.appendingPathComponent("words"), accountID: person, memory: MyWritingMemory()),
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

    private func startApp() {
        var disk = MyWritingDisk.live
        let write = disk.write
        disk.write = { [weak self] data, file in
            if MainActor.assumeIsolated({ self?.isDiskFull == true }) { throw CocoaError(.fileWriteOutOfSpace) }
            // As `write`, without waiting for the drive.
            guard MainActor.assumeIsolated({ self != nil }) else { return try write(data, file) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        cloud = FriendTestCloud(server, me: me)
        sender = Sender(
            zone: Self.zone(false), account: me, journal: FriendJournal(root: root.appendingPathComponent("journal"), accountID: me),
            writing: MyWriting(root: root.appendingPathComponent("words"), accountID: me, disk: disk, memory: memory),
            source: cloud, sink: cloud
        )
    }

    private func openPage() async {
        let sender = sender!
        let page = FriendReadingModel(
            card: FriendShelfCard(zone: Self.zone(false), title: "Card", photos: 1, cover: nil, people: [], isMine: false, someoneAsks: false),
            tools: FriendReadingTools(
                read: { try await sender.read().reading }, names: { [:] }, picture: { _ in nil }, keepOnly: { _ in }, close: {}, sender: sender
            )
        )
        pages.append(page)
        await page.refresh()
        await rest()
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
        pages = []
        fields = []
        closed = []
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

    private func check(files: URL? = nil, _ when: String) {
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

    /// Every open piece of writing is in a row, or in the field where one
    /// would look for it.
    private func checkSeen(_ page: FriendReadingModel) {
        guard let writing = page.writing, let shown = page.page else { return }
        writing.closeEditor()
        var seen = Set(writing.unsent.map(\.text))
        func look(_ open: () -> Void) {
            open()
            if let editor = writing.editor { seen.insert(editor.text) }
            writing.closeEditor()
        }
        look { writing.write(at: nil) }
        for photo in shown.pictures.compactMap(\.photo) { look { writing.write(at: photo) } }
        for words in shown.opening + shown.days.flatMap(\.photos).flatMap(\.words) where writing.mayEdit(words) { look { writing.edit(words) } }
        for entry in (try? sender.writing.contents().entries) ?? [] {
            guard let text = entry.openDraft.flatMap({ $0.changesNothing ? nil : $0.text }) ?? (entry.isOpenEnd ? entry.submissions.last?.text : nil)
            else { continue }
            if !seen.contains(text) { fail("Hidden: \(text) in \(entry)\nseen \(seen)\nrows \(writing.unsent)") }
        }
        note("seen in the end")
        gather()
    }

    // MARK: Steps

    func go(steps: Int) async {
        await openPage()
        for _ in 0 ..< steps where failure == nil {
            await step()
            if let files = killed {
                killed = nil
                server.isReachable = true
                startAgain(from: files)
                note("crash while sending")
            }
            await rest()
            check(log.last ?? "")
        }
        // All is well again, and the app starts anew.
        log.append("the end")
        isDiskFull = false
        server.isReachable = true
        server.isStorageFull = false
        sender.writing.save()
        saved()
        startAgain(from: copyOfTheDisk())
        await openPage()
        for words in pages[0].writing?.unsent ?? [] where words.state == .unanswered { await pages[0].writing?.check(words) }
        await rest()
        check("the end")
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
            let mine = (page.page.map { $0.opening + $0.days.flatMap(\.photos).flatMap(\.words) } ?? []).map(\.id)
            for id in mine {
                await send {
                    let now = page.page.map { $0.opening + $0.days.flatMap(\.photos).flatMap(\.words) } ?? []
                    if let words = now.first(where: { $0.id == id }) { writing.edit(words) }
                }
            }
        }
    }

    private func step() async {
        if pages.isEmpty {
            log.append("open a page")
            note("reopened")
            await openPage()
            return
        }
        let page = pick(pages)!
        guard let writing = page.writing else { return }
        if isDiskFull || server.isStorageFull || !server.isReachable, chance(25) {
            log.append("all is well again")
            isDiskFull = false
            server.isStorageFull = false
            server.isReachable = true
        }
        switch Int.random(in: 0 ..< 100, using: &random) {
        case 0 ..< 22:
            if let field = pick(fields) { type(in: field) } else { await openField(page, writing) }
        case 22 ..< 34: await openField(page, writing)
        case 34 ..< 50: await send()
        case 50 ..< 53:
            log.append("autosave")
            note("autosaved")
            sender.writing.save()
            saved()
        case 53 ..< 57:
            guard let field = pick(fields) else { return }
            log.append("close the field")
            leave(field, writing: writing)
        case 57 ..< 60: empty(writing: writing)
        case 60 ..< 64:
            guard let words = pick(writing.unsent) else { return }
            await onTheWay("again: \(words.text), \(words.state)") {
                if words.state == .unanswered {
                    self.note("checked")
                    await writing.check(words)
                } else {
                    self.note("tried again")
                    await writing.tryAgain(words)
                }
            }
        case 64 ..< 70: await delete(page, writing)
        case 70 ..< 78: await elsewhere()
        case 78 ..< 82:
            isDiskFull.toggle()
            if isDiskFull { note("disk full") }
            log.append("disk full \(isDiskFull)")
        case 82 ..< 85: server.isStorageFull.toggle(); log.append("iCloud full \(server.isStorageFull)")
        case 85 ..< 88: server.isReachable.toggle(); log.append("reachable \(server.isReachable)")
        case 88 ..< 91:
            log.append("read again")
            await page.refresh()
            saved()
        case 91 ..< 93:
            log.append("close the page")
            closePage(pages.firstIndex { $0 === page }!)
        case 93 ..< 95:
            guard pages.count < 2 else { return }
            log.append("second page")
            note("second page")
            await openPage()
        case 95 ..< 96:
            log.append("another account, and back")
            note("account")
            changeAccount()
        case 96 ..< 98:
            log.append("crash, without \(onlyInMemory.sorted())")
            note("crash")
            startAgain(from: copyOfTheDisk())
        default: late()
        }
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
        if field.isDone {
            note("late in a closed field")
            // What the person emptied away or changed comes back with it.
            mustStay.formUnion(Self.split(field.text))
            onlyInMemory.formUnion(Self.split(field.text))
        }
        mustStay.insert(word)
        onlyInMemory.insert(word)
        let piece = field.entryID
        field.text += field.text.isEmpty ? word : " \(word)"
        // Another field had gone on with the same words: now there are two.
        if field.entryID != piece { mayBeTwice.formUnion(Self.split(field.text)) }
        saved()
    }

    private func openField(_ page: FriendReadingModel, _ writing: FriendWritingModel) async {
        let photo = chance(25) ? nil : pick(page.page?.pictures.compactMap(\.photo) ?? [])
        guard page.page != nil, writing.mayWrite else { return }
        if chance(25) {
            fields.append(writing.newWords(at: photo))
            log.append("field on the page: \"\(fields.last!.text)\"")
            return
        }
        guard writing.editor == nil else { return }
        let mine = (page.page.map { $0.opening + $0.days.flatMap(\.photos).flatMap(\.words) } ?? []).filter(writing.mayEdit)
        if chance(65), let words = pick(mine) {
            writing.edit(words)
        } else if chance(30), let words = pick(writing.unsent) {
            writing.open(words)
        } else {
            writing.write(at: photo)
        }
        gather()
        if let editor = writing.editor { log.append("open \"\(editor.text)\", record \(editor.record ?? "-"), \(editor.stage)") }
    }

    private func leave(_ field: FriendWordsEditor, writing: FriendWritingModel) {
        if field === writing.editor { writing.closeEditor() } else { field.leave(stopsSending: chance(50)) }
        saved()
        gather()
    }

    private func empty(writing: FriendWritingModel) {
        guard let field = pick(fields.filter { $0.stage == .writing }) else { return }
        log.append("empty \"\(field.text)\"")
        note("emptied")
        let gone = Self.split(field.text)
        mustStay.subtract(gone)
        onlyInMemory.subtract(gone)
        field.text = ""
        leave(field, writing: writing)
    }

    private func send() async {
        guard let field = pick(fields) else { return }
        switch field.stage {
        case .writing:
            guard field.maySend else { return }
            await onTheWay("send \"\(field.text)\"", savesFirst: true) { await field.send()?.value }
        case .compare:
            note("compare")
            if chance(60) {
                await onTheWay("use mine: \"\(field.text)\"", savesFirst: true) { field.useMine() }
            } else {
                log.append("keep theirs, mine \"\(field.text)\"")
                field.keepTheirs()
            }
        case .full(let state):
            note("full")
            await onTheWay("full, \(state)", savesFirst: true) { if field.mayCheck { await field.check() } else { await field.send()?.value } }
        case .sending: return
        }
        if field.isDone { note("added") }
    }

    /// While it is on its way, anything may happen.
    private func onTheWay(_ name: String, savesFirst: Bool = false, _ work: () async -> Void) async {
        guard !isSending else { return }
        log.append(name)
        note("sent")
        if savesFirst { saved() }
        isSending = true
        if chance(30) { cloud.deliveries = [pick([.answerLost, .never, .answerLost])!] + (chance(40) ? [.never] : []) }
        cloud.beforePage = { if self.chance(15) { self.late() } }
        cloud.beforeSend = { await self.meanwhile("before") }
        cloud.meanwhile = { await self.meanwhile("after") }
        await work()
        await rest()
        cloud.beforePage = {}
        cloud.beforeSend = {}
        cloud.meanwhile = {}
        cloud.deliveries = []
        isSending = false
        if pages.contains(where: { $0.writing?.unsent.contains { $0.state == .unanswered } == true }) { note("unanswered") }
    }

    private func meanwhile(_ when: String) async {
        guard killed == nil, chance(45) else { return }
        log.append("  \(when) the request:")
        switch Int.random(in: 0 ..< 12, using: &random) {
        case 0 ..< 5: late()
        case 5:
            sender.writing.save()
            saved()
        case 6:
            if let page = pick(pages), let writing = page.writing, let field = pick(fields) { log.append("  close"); leave(field, writing: writing) }
        case 7: if !pages.isEmpty { log.append("  close the page"); closePage(0) }
        case 8: await elsewhere()
        case 9: isDiskFull.toggle(); log.append("  disk full \(isDiskFull)")
        case 10: log.append("  another account"); changeAccount()
        default:
            // What the files are now is all that is left; nothing of this app
            // reaches iCloud from here on.
            log.append("  killed, without \(onlyInMemory.sorted())")
            check("killed")
            killed = copyOfTheDisk()
            server.isReachable = false
        }
    }

    private func changeAccount() {
        sender.journal.close()
        sender.writing.close()
        while !pages.isEmpty { closePage(0, forgetting: true) }
        let (before, meanwhile, page) = (cloud.beforeSend, cloud.meanwhile, cloud.beforePage)
        startApp()
        (cloud.beforeSend, cloud.meanwhile, cloud.beforePage) = (before, meanwhile, page)
    }

    private func delete(_ page: FriendReadingModel, _ writing: FriendWritingModel) async {
        if writing.editor == nil, let shown = page.page,
           let words = pick((shown.opening + shown.days.flatMap(\.photos).flatMap(\.words)).filter(writing.mayEdit)) {
            writing.edit(words)
            gather()
        }
        guard let field = pick(fields.filter { $0.record != nil && $0.stage == .writing }), let name = field.record else { return }
        let text = onServer.first { $0.name == name }?.text ?? ""
        await onTheWay("delete \(name): \"\(text)\", mine \"\(field.text)\"") {
            // Now and then the words can't be had.
            if self.chance(50) { self.cloud.unread = [name] }
            field.deleteFromChapter()
            await self.rest()
            self.cloud.unread = []
        }
        if killed == nil, !text.isEmpty, !onServer.contains(where: { $0.name == name }) {
            note("deleted")
            mustStay.formUnion(Self.split(text).filter { $0.hasPrefix("mac") })
        }
    }

    /// The person's Mac changes their words, or the starter takes something
    /// out.
    private func elsewhere() async {
        guard server.isReachable, !server.isStorageFull else { return }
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
