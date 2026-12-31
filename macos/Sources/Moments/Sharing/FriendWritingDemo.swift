#if DEBUG
// high-risk: sharing: stands in for iCloud while somebody writes in the made-up chapter, never iCloud
import Foundation
import MomentsCore

/// What iCloud does for one chapter, as far as the pages need it: versions,
/// one answer for a whole request, and the troubles of `FriendReadingDemo`.
@MainActor
final class FriendWritingDemo: FriendChapterSource, FriendChapterSink {
    struct Request {
        let saves: [FriendSave]
        let deletes: [String]
    }

    private let state: FriendReadingDemo.State
    private var records: [FriendStoredRecord] = []
    private var tags: [String: Int] = [:]
    private var reads = 0
    /// Nothing is reached before then.
    private var back: Date?

    private let end: FriendEndDemo
    /// So many requests from now on get no answer.
    var unanswered = 0

    init(_ state: FriendReadingDemo.State, end: FriendEndDemo) {
        self.state = state
        self.end = end
    }

    func fill(_ records: [FriendStoredRecord]) {
        self.records = records
        for record in records { tags[record.name] = 1 }
    }

    /// Where the drafts and the journal of the demo are kept. They stay for
    /// the next start only with this argument.
    static let keepArgument = "-MomentsFriendKeepWriting"

    static func folder(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> URL {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: "friend-demo-writing", directoryHint: .isDirectory)
        if !arguments.contains(keepArgument) { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    // MARK: Reading

    func account() async throws -> String { "_me" }

    func page(after _: Int?, withPictures _: Bool, check: () throws -> Void) async throws -> FriendReadPage<Int> {
        reads += 1
        if end.isOver { throw FriendReadFailure.notThere }
        if state == .never || [.offline, .offlineSince].contains(state) && reads > 1 { throw FriendReadFailure.wait(seconds: 1) }
        if state == .closed || state == .closedLater && reads > 1 { throw FriendReadFailure.notThere }
        if let back, back > Date() { throw FriendReadFailure.wait(seconds: 1) }
        // Another device of this person changed their words after the page came.
        if state == .changed, reads == 2, let index = records.firstIndex(where: { $0.type == "Memory" && $0.creator == "_me" }) {
            records[index].fields["text"] = .string(FriendChaptersDemo.say("豆腐和热茶都比雨好喝。", "Both the tofu and the tea were better than the rain."))
            tags[records[index].name, default: 0] += 1
        }
        if state == .goneBefore, reads == 2 {
            records.removeAll { $0.type == "PreviewAsset" && $0.name.hasSuffix("_20261129T101200") }
        }
        try check()
        let items = records.map { (record: FriendStoredRecord) -> FriendReadPage<Int>.Item in
            FriendReadPage<Int>.Item(record: record, systemFields: Data("\(tags[record.name] ?? 0)".utf8))
        }
        return FriendReadPage<Int>(items: items, deleted: [], members: nil, token: reads, moreComing: false)
    }

    // MARK: Sending

    func request(_ saves: [FriendSave], deleting names: [String]) throws -> Request { Request(saves: saves, deletes: names) }

    func send(_ request: Request) async -> FriendAnswer {
        // Long enough to see that something is on its way.
        try? await Task.sleep(for: .milliseconds(300))
        let names: [String] = request.saves.map(\.name) + request.deletes
        if unanswered > 0 {
            unanswered -= 1
            return FriendAnswer(records: [:], whole: .wait(seconds: 1))
        }
        // The way out, in a request of its own.
        if names == [FriendRecordName.share] {
            return end.leave() ? FriendAnswer(records: [names[0]: .saved], whole: nil) : FriendAnswer(records: [:], whole: .wait(seconds: 1))
        }
        if state == .full, request.saves.contains(where: { $0.type != "Trip" }) {
            let refused = names.map { (name: String) in (name, FriendAnswer.Record.refused(.storageFull)) }
            return FriendAnswer(records: Dictionary(uniqueKeysWithValues: refused), whole: nil)
        }
        let old: Set<String> = Set(request.saves.filter { (save: FriendSave) -> Bool in
            save.systemFields.map { String(decoding: $0, as: UTF8.self) } != tags[save.name].map(String.init)
        }.map(\.name))
        guard old.isEmpty else {
            let refused = names.map { (name: String) in (name, FriendAnswer.Record.refused(old.contains(name) ? .conflict : .together)) }
            return FriendAnswer(records: Dictionary(uniqueKeysWithValues: refused), whole: nil)
        }
        for save in request.saves { keep(save) }
        records.removeAll { request.deletes.contains($0.name) }
        for name in request.deletes { tags[name] = nil }
        if state == .gone, let under = request.saves.compactMap({ $0.fields["mediaID"]?.stringValue }).first {
            records.removeAll { $0.name == under }
        }
        // It arrived, but nobody hears so for a while.
        if state == .lost, back == nil {
            back = Date().addingTimeInterval(12)
            return FriendAnswer(records: [:], whole: .wait(seconds: 1))
        }
        return FriendAnswer(records: Dictionary(uniqueKeysWithValues: names.map { ($0, .saved) }), whole: nil)
    }

    private func keep(_ save: FriendSave) {
        tags[save.name, default: 0] += 1
        if let index = records.firstIndex(where: { $0.name == save.name }) {
            records[index].fields = save.fields
            records[index].modifier = "_me"
        } else {
            records.append(FriendStoredRecord(
                type: save.type, name: save.name, creator: "_me", modifier: "_me", created: Date(), fields: save.fields
            ))
        }
    }
}
#endif
