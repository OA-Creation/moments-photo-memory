#if DEBUG
// high-risk: sharing: made-up words of one person for UI tests and screenshots, never iCloud
import Foundation
import MomentsCore

/// What "What I wrote" holds before the made-up chapter opens, written into
/// the demo's own folder. Without the argument there is nothing.
@MainActor
enum FriendMyWordsDemo {
    enum State: String {
        /// The approved mock-up: one without an answer, a draft, two added.
        case some
        /// Also a file that can't be read, and words that were set aside.
        case damaged
        /// 200 pieces and a very long one.
        case many
    }

    static let launchArgument = "-MomentsFriendWordsDemo"

    /// - Parameters:
    ///   - lamp: my words in the chapter, as whose answer never came.
    ///   - me: my own record there, which the lost request quoted.
    static func fill(
        _ state: String?, writing: MyWriting, journal: FriendJournal, folder: URL, zone: FriendChapterZone, lamp: FriendStoredRecord?,
        me: FriendStoredRecord?
    ) {
        guard let state = state.flatMap(State.init), (try? writing.contents().entries.isEmpty) == true else { return }
        func say(_ chinese: String, _ other: String) -> String { FriendChaptersDemo.say(chinese, other) }
        let place = MyWriting.Place(chapterID: zone.zoneName)
        // The day of the approved mock-up, so that screenshots compare.
        let day: Date = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 12)) ?? .now
        func keep(_ text: String, id: String, wasAdded: Bool? = true, minute: Double, record: String? = nil, at place: MyWriting.Place) {
            try? writing.keepSubmission(text, submissionID: "s" + id, id: id, place: place, record: record, now: day.addingTimeInterval(minute * 60))
            if let wasAdded { try? writing.settle(submissionID: "s" + id, id: id, wasAdded: wasAdded) }
        }
        keep(say("竹子比我想的高好多。", "The bamboo is so much taller than I thought."), id: "bamboo", minute: 2, at: place)
        keep(say("这家店我也去过。", "I’ve been to this shop too."), id: "shop", minute: 1, at: place)
        try? writing.keepDraft(say("下次带上我。", "Take me along next time."), id: "draft", place: place, now: day.addingTimeInterval(180))
        if let lamp, let me, let text = lamp.fields["text"]?.stringValue, let stored = me.fields["name"]?.stringValue,
           case .known(let old) = FriendWriting.read(stored) {
            keep(
                text, id: "lamp", wasAdded: nil, minute: 4, record: lamp.name,
                at: .init(chapterID: zone.zoneName, photoID: lamp.fields["mediaID"]?.stringValue)
            )
            try? journal.begin(FriendAction(
                .post, in: zone, person: "_me", period: old.period, records: [lamp.name], writer: .init(systemFields: Data("0".utf8), writing: old),
                words: [.init(record: lamp.name, entryID: "lamp", submissionID: "slamp")]
            ))
        }
        switch state {
        case .some: break
        case .damaged:
            keep(say("先不加了。", "Not this one."), id: "aside", wasAdded: false, minute: -5, at: place)
            try? writing.keepUnsent(id: "aside", isSetAside: true)
            keep("x", id: "broken", minute: -6, at: place)
            let files: [URL] = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            for file in files where file.lastPathComponent == "broken.json" { try? Data("{".utf8).write(to: file) }
        case .many:
            keep(String(repeating: say("那天的雨下了很久。", "It rained for a long time. "), count: 400), id: "long", minute: -5, at: place)
            for index in 0 ..< 200 { keep("\(index + 1)", id: "n\(index)", minute: -10 - Double(index), at: place) }
        }
    }
}
#endif
