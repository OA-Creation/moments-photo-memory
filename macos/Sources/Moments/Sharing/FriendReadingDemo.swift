#if DEBUG
// high-risk: sharing: a made-up chapter with friends to read and write in, for UI tests and screenshots, never iCloud
import Foundation
import MomentsCore

/// The chapter of the approved mock-ups: 16 photos by Mia, Jonas and me.
/// Its records go through the same reading and sending as those of iCloud.
@MainActor
final class FriendReadingDemo {
    enum State: String {
        case whole
        /// One photo wasn't read, and one picture can't be had.
        case missing
        /// The first read is whole, every later one finds no network. So
        /// words are surely not sent.
        case offline
        /// As `offline`, and the first read was days ago.
        case offlineSince
        /// Never read, and no network.
        case never
        /// Closed under its reader.
        case closed
        /// The first read is whole, then it closed.
        case closedLater
        /// Somebody else signs in while it is open.
        case account
        case newer
        /// iCloud doesn't tell the others' names.
        case nameless
        /// 60 more photos, to scroll.
        case many
        /// Mia's iCloud has no space for more words and photos.
        case full
        /// The first words arrive, but iCloud's answer doesn't.
        case lost
        /// One's own words are changed on another device once they are shown.
        case changed
        /// A photo is taken out while words under it are on their way.
        case gone
        /// The same photo went just before they are sent, so they aren't.
        case goneBefore
    }

    static let launchArgument = "-MomentsFriendReadDemo"

    private let state: State
    private let zone: FriendChapterZone
    private let cloud: FriendWritingDemo
    private let reader: FriendChapterReader<FriendWritingDemo>
    private let journal: FriendJournal
    private let sender: FriendSender<FriendWritingDemo, FriendWritingDemo>
    private var records: [FriendStoredRecord] = []
    /// By name of the photo.
    private var pictures: [String: Int] = [:]
    private var lost: FriendPhotoID?
    /// Only in the chapter that I started.
    private var people: FriendPeopleModel?
    private var stay: FriendStayModel?
    private var stop: FriendStopModel?

    /// - Parameters:
    ///   - people: what `FriendPeopleDemo` shows, in a chapter of mine.
    ///   - words: what `FriendMyWordsDemo` puts under "What I wrote".
    ///   - end: how leaving or stopping it goes.
    init(_ state: String?, zone: FriendChapterZone, people: String? = nil, words: String? = nil, end: FriendEndDemo) {
        let state: State = state.flatMap(State.init) ?? .whole
        self.state = state
        self.zone = zone
        let cloud = FriendWritingDemo(state, end: end)
        self.cloud = cloud
        reader = FriendChapterReader(zone: zone, account: "_me", source: cloud)
        let folder: URL = FriendWritingDemo.folder()
        journal = FriendJournal(root: folder.appending(path: "journal", directoryHint: .isDirectory), accountID: "_me")
        sender = FriendSender(
            zone: zone, account: "_me", journal: journal,
            writing: MyWriting(root: folder.appending(path: "words", directoryHint: .isDirectory), accountID: "_me"),
            source: cloud, sink: cloud
        )
        fill()
        if isMine {
            fillPeople(FriendPeopleDemo(people, cloud: cloud, zone: zone))
            #if os(macOS)
            stop = FriendStopModel(zone: zone, door: FriendEndDemo.Stop(end, reader), writing: sender.writing)
            #endif
        } else {
            stay = end.stay(in: zone, journal: journal, cloud: cloud, words: sender)
        }
        cloud.fill(records)
        guard words != nil else { return }
        let me: String = FriendRecordName.writer(account: "_me", zoneName: zone.zoneName)
        FriendMyWordsDemo.fill(
            words, writing: sender.writing, journal: journal, folder: folder, zone: zone,
            lamp: records.last { $0.type == "Memory" && $0.creator == "_me" }, me: records.first { $0.name == me }
        )
        // The look when the chapter opens hears nothing, "Check" does.
        cloud.unanswered = 1
    }

    var myWords: MyWordsTools {
        MyWordsTools(writing: sender.writing, journal: journal) { [sender] (_: FriendChapterZone) -> (any FriendContributing)? in sender }
    }

    private var isMine: Bool { zone.database == .privateDatabase }

    /// In my chapter, Mia's part is mine and mine is Jonas's.
    private func person(_ account: String) -> String {
        guard isMine else { return account }
        return account == "_demo" ? "_me" : "_jonas"
    }

    private func fillPeople(_ demo: FriendPeopleDemo) {
        add("Trip", FriendRecordName.writer(account: "_jonas", zoneName: zone.zoneName), by: "_demo",
            ["name": .string(stayed(demo.jonas, "jonas"))])
        let door = FriendStarterCloudDoor(zone: zone, account: "_me", journal: journal, source: cloud, cloud: demo, sink: cloud)
        people = FriendPeopleModel(zone: zone, account: "_me", door: FriendPeopleDemo.Door(door, demo), writing: sender.writing) { () async -> URL? in
            URL(string: "https://www.icloud.com/share/demo")
        }
    }

    var tools: FriendReadingTools {
        FriendReadingTools(
            read: { () async throws -> FriendChapterReading in
                if self.state == .account {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        FriendChaptersHost.shared.demoAccountID = "_somebodyElse"
                    }
                }
                let chapter = try await self.reader.read()
                self.stay?.saw(chapter)
                return chapter.reading
            },
            names: { () async -> [String: String] in
                self.state == .nameless ? [:] : [
                    "_demo": FriendChaptersDemo.say("小满", "Mia"), "_jonas": FriendChaptersDemo.say("阿哲", "Jonas"),
                ]
            },
            picture: { (photo: FriendPhotoID) async -> URL? in
                if self.state == .never || photo == self.lost { return nil }
                return FriendChaptersDemo.picture(self.pictures[photo.name] ?? 0)
            },
            keepOnly: { (_: Set<FriendPhotoID>) in },
            close: {},
            sender: sender,
            people: people,
            stay: stay,
            stop: stop,
            list: { () async -> FriendList? in
                guard self.state != .never, self.state != .offline else { return nil }
                return FriendList(starter: FriendChaptersDemo.say("小满", "Mia"), members: [
                    FriendMember(id: 0, account: "_jonas", name: FriendChaptersDemo.say("阿哲", "Jonas"), isIn: true),
                    FriendMember(id: 1, account: "_me", name: nil, isIn: true),
                ])
            }
        )
    }

    private func fill() {
        func say(_ chinese: String, _ other: String) -> String { FriendChaptersDemo.say(chinese, other) }
        add("Trip", "chapter1", by: "_demo", ["name": .string(say("京都的秋天", "Autumn in Kyoto"))])
        add("Trip", FriendRecordName.writer(account: "_me", zoneName: zone.zoneName), by: "_demo",
            ["name": .string(isMine ? FriendWriting.admitted().stored : stayed("open", "me"))])
        write(say("第一次在秋天来，走到哪里都是红的。", "First time here in autumn. Red wherever we walked."), by: "_demo")
        for minute in 0 ..< 3 { photo("20261127T1\(minute)1500", by: "_demo") }
        photo("20261128T093000", by: "_jonas")
        let first = photo("20261129T101200", by: "_demo")
        write(say("下了一阵小雨，躲进一家豆腐店。老板娘给我们倒了两杯热茶，说雨十分钟就停。",
                  "A little rain, so we hid in a tofu shop. The owner poured us hot tea and said it would stop in ten minutes."),
              by: "_demo", under: first)
        write(say("豆腐比雨还好喝。", "The tofu was better than the rain."), by: "_me", under: first)
        let bamboo = id("20261129T113000")
        write(say("竹子比我想的高好多。", "The bamboo is so much taller than I thought."), by: "_me", under: bamboo)
        photo("20261129T140500", by: "_jonas")
        photo("20261129T152000", by: "_me")
        let river = photo("20261130T142000", by: "_jonas")
        write(say("原来那天你们也在河边。", "So you were by the river that day too."), by: "_demo", under: river)
        write(say("这张是我从对岸拍的。", "I took this one from the other side."), by: "_jonas", under: river)
        write(say("那盏灯后来亮了吗？", "Did that lamp ever light up?"), by: "_me", under: river)
        photo("20261130T143500", by: "_demo")
        photo("20261130T174000", by: "_jonas")
        photo("20261130T180000", by: "_jonas")
        photo("20261130T181000", by: "_demo")
        let last = photo("20261201T090000", by: "_demo")
        photo("20261201T093000", by: "_jonas")
        photo("none-20261229T100000Z", by: "_jonas")
        photo("none-20261229T100100Z", by: "_me")
        switch state {
        case .missing:
            if let index = records.firstIndex(where: { $0.name == river.name }) { records[index].isRead = false }
            lost = last
        case .newer:
            add("PreviewAsset", "photo2_\(String(repeating: "b", count: 32))_x", by: "_jonas")
            add("Memory", "entry2_" + String(repeating: "c", count: 32), by: "_jonas")
        case .many:
            for index in 0 ..< 60 { photo("20261202T1\(index / 10)0\(index % 10)00", by: index % 2 == 0 ? "_demo" : "_jonas") }
        case .whole, .offline, .offlineSince, .never, .closed, .closedLater, .account, .nameless, .full, .lost, .changed, .gone, .goneBefore: break
        }
    }

    /// What the chapter keeps of somebody's stay, of which its photos are.
    private func stayed(_ state: String, _ person: String) -> String {
        "1 \(state) \(String(repeating: "a", count: 32)) used \(random(person))"
    }

    private func id(_ time: String) -> FriendPhotoID {
        FriendPhotoID(name: "photo1_\(String(repeating: "a", count: 32))_\(random(time))_1_\(time)")!
    }

    /// The same at each start, so that a draft finds its place again.
    private func random(_ of: String) -> String { String(FilmHash.sha256Hex(Data(of.utf8)).prefix(32)) }

    @discardableResult
    private func photo(_ time: String, by account: String) -> FriendPhotoID {
        let photo: FriendPhotoID = id(time)
        pictures[photo.name] = pictures.count
        add("PreviewAsset", photo.name, by: account)
        return photo
    }

    private func write(_ text: String, by account: String, under photo: FriendPhotoID? = nil) {
        var fields: [String: SyncValue] = ["text": .string(text)]
        if let photo { fields["mediaID"] = .string(photo.name) }
        add("Memory", "entry1_" + random("words \(records.count)"), by: account, fields)
    }

    private func add(_ type: String, _ name: String, by account: String, _ fields: [String: SyncValue] = [:]) {
        let account: String = person(account)
        records.append(FriendStoredRecord(
            type: type, name: name, creator: account, modifier: account,
            created: Date(timeIntervalSince1970: 1_796_000_000 + Double(records.count)), fields: fields
        ))
    }
}
#endif
