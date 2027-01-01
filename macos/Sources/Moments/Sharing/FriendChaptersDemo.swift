#if DEBUG
// high-risk: sharing: made-up chapters with friends for UI tests and screenshots, never iCloud
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// `-MomentsFriendDemo <state>` shows the pages of chapters with friends in
/// that state, only together with `-MomentsUITesting`. It asks nobody and
/// leaves `FriendChapterFlag` off, so CloudKit is never called.
///
/// `-MomentsFriendReadDemo <state>` says how the chapter reads once its card
/// is opened, and what happens to words that are written there
/// (`FriendReadingDemo`). `-MomentsFriendKeepWriting` keeps what was written
/// before the last start. `-MomentsFriendPeopleDemo <state>` says who is in
/// the chapter that I started, with `asks` (`FriendPeopleDemo`).
/// `-MomentsFriendEndDemo <state>` says how leaving or stopping it goes
/// (`FriendEndDemo`). `-MomentsFriendWordsDemo <state>` says what I wrote
/// before (`FriendMyWordsDemo`).
///
/// What a pasted link does is told by its last part: `demo-yes` may go in,
/// `demo-gone` leads nowhere, `demo-offline` isn't reached, `demo-newer` is
/// from a newer app, `demo-lost` gets no answer, any other one is asked.
@MainActor
enum FriendChaptersDemo {
    enum State: String {
        case empty, list, asks, asked, unknown, incomplete
        /// A Mac with macOS 15: nobody can ask to join there.
        case oldSystem
    }

    nonisolated static let launchArgument = "-MomentsFriendDemo"
    /// `-MomentsFriendDemoLink <link>`: as if the system had handed it over.
    static let linkArgument = "-MomentsFriendDemoLink"

    /// The made-up chapters have a made-up today as well. Otherwise their days
    /// gain a year, as in "Dec 29, 2026", once that year is over.
    nonisolated static let today: Date? = {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        return arguments.contains("-MomentsUITesting") && arguments.contains(launchArgument) ? day(29) : nil
    }()

    static func startIfAsked(_ arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains("-MomentsUITesting"), let state = value(after: launchArgument, in: arguments).flatMap(State.init) else { return }
        let host = FriendChaptersHost.shared
        let made = Made(state)
        let end = FriendEndDemo(value(after: FriendEndDemo.launchArgument, in: arguments))
        made.end = end
        let reading = FriendReadingDemo(
            value(after: FriendReadingDemo.launchArgument, in: arguments), zone: made.zone,
            people: value(after: FriendPeopleDemo.launchArgument, in: arguments),
            words: value(after: FriendMyWordsDemo.launchArgument, in: arguments), end: end
        )
        if value(after: FriendReadingDemo.launchArgument, in: arguments) == FriendReadingDemo.State.offlineSince.rawValue {
            // The day of the approved mock-up, so that screenshots compare.
            host.demoNow = { () -> Date in day(27) }
        }
        host.use(made.tools, reading: { (_: FriendChapterZone) -> FriendReadingTools in reading.tools }, words: reading.myWords)
        if let link = value(after: linkArgument, in: arguments).flatMap({ FriendChapterLink(pasted: $0) }) { host.open(link) }
    }

    private static func value(after key: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: key), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    @MainActor
    private final class Made {
        private let state: State
        private var isIn: Bool
        private var requests: [FriendRequestNote] = []
        let zone: FriendChapterZone
        var end: FriendEndDemo?
        private let cover: FriendPhotoID? = FriendPhotoID.newGroup(
            [FriendPhotoTime(captured: Date(timeIntervalSince1970: 1_796_000_000), in: .gmt, addedAt: Date(timeIntervalSince1970: 1_796_000_000))],
            period: String(repeating: "a", count: 32)
        ).first

        init(_ state: State) {
            self.state = state
            // Mine, and somebody asks.
            let isMine: Bool = state == .asks
            zone = FriendChapterZone(
                zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", zoneOwnerName: isMine ? "_me" : "_demo",
                database: isMine ? .privateDatabase : .sharedDatabase
            )!
            isIn = [.list, .asks, .incomplete].contains(state)
            if state == .asked || state == .unknown { note("demo", isConfirmed: state == .asked) }
        }

        var tools: FriendChaptersTools {
            FriendChaptersTools(
                canAsk: state != .oldSystem,
                read: { (_: [FriendShelfCard]) async throws -> FriendShelfRead in
                    FriendShelfRead(cards: self.isIn && self.end?.isOver != true ? [self.card] : [], isWhole: self.state != .incomplete)
                },
                requests: { self.requests },
                forget: { (id: String) in self.requests.removeAll { $0.id == id } },
                open: { (link: FriendChapterLink) async -> FriendEntry in
                    switch link.url.lastPathComponent {
                    case "demo-yes": self.isIn ? .own(self.zone) : .mayAccept(self.zone)
                    case "demo-gone": .leadsNowhere
                    case "demo-offline": .notKnown(why: .wait(seconds: 1))
                    case "demo-newer": .newerVersion
                    default: .canAsk
                    }
                },
                accept: { (_: FriendChapterLink) async -> FriendEntry in
                    self.isIn = true
                    return .own(self.zone)
                },
                ask: { (link: FriendChapterLink) async throws -> FriendAskOutcome in
                    let name: String = link.url.lastPathComponent
                    switch name {
                    case "demo-yes": throw FriendNotAsked.meaning(self.isIn ? .isIn(self.zone) : .invited(self.zone))
                    case "demo-gone": throw FriendNotAsked.leadsNowhere
                    case "demo-offline": throw FriendSendTrouble.wait(seconds: 1)
                    case "demo-newer": throw FriendNotAsked.meaning(.newerVersion)
                    case "demo-lost": return .notConfirmed(self.note(name, isConfirmed: false), why: .wait(seconds: 1))
                    default: return .submitted(self.note(name, isConfirmed: true))
                    }
                },
                picture: { (_: FriendChapterZone, _: FriendPhotoID) async -> URL? in FriendChaptersDemo.picture() }
            )
        }

        private var card: FriendShelfCard {
            let asks: Bool = state == .asks
            let jonas = FriendShelfCard.Person(name: say("阿哲", "Jonas"), isMe: false)
            let mia = FriendShelfCard.Person(name: say("小满", "Mia"), isMe: false)
            let me = FriendShelfCard.Person(name: nil, isMe: true)
            return FriendShelfCard(
                zone: zone, title: say("京都的秋天", "Autumn in Kyoto"), photos: asks ? 15 : 16, cover: cover,
                people: asks ? [jonas, me] : [mia, jonas, me], isMine: asks, someoneAsks: asks
            )
        }

        @discardableResult
        private func note(_ id: String, isConfirmed: Bool) -> FriendRequestNote {
            // The day of the approved mock-up, so that screenshots compare.
            let note = FriendRequestNote(id: id, askedAt: FriendChaptersDemo.day(29), isConfirmed: isConfirmed)
            requests.removeAll { $0.id == id }
            requests.insert(note, at: 0)
            return note
        }

        private func say(_ chinese: String, _ other: String) -> String {
            FriendChaptersDemo.say(chinese, other)
        }
    }

    /// Of December, as in the mock-ups.
    nonisolated static func day(_ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 12)) ?? .now
    }

    static func say(_ chinese: String, _ other: String) -> String {
        Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? chinese : other
    }

    /// Drawn hills, no photo: each number in other colours.
    static func picture(_ number: Int = 0) -> URL? {
        let file: URL = FileManager.default.temporaryDirectory.appending(path: "friend-demo-\(number).jpg", directoryHint: .notDirectory)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let turn: CGFloat = CGFloat(number % 5) * 0.12
        guard let context = CGContext(
            data: nil, width: 900, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 0.89 - turn, green: 0.73, blue: 0.55 + turn, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
        context.setFillColor(red: 0.97, green: 0.87, blue: 0.68, alpha: 1)
        context.fillEllipse(in: CGRect(x: 530, y: 330, width: 230, height: 230))
        context.setFillColor(red: 0.78 - turn, green: 0.31 + turn / 2, blue: 0.18 + turn, alpha: 1)
        context.addLines(between: [
            CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 200), CGPoint(x: 240, y: 440), CGPoint(x: 450, y: 220),
            CGPoint(x: 600, y: 350), CGPoint(x: 900, y: 120), CGPoint(x: 900, y: 0),
        ])
        context.fillPath()
        guard let image = context.makeImage(),
              let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? file : nil
    }
}
#endif
