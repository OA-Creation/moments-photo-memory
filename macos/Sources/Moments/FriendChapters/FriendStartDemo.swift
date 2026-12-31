#if DEBUG
// high-risk: sharing: a made-up iCloud for starting a chapter with friends in UI tests, never the real one
import Foundation
import MomentsCore
import SwiftData

/// `-MomentsFriendStartDemo <state>`, together with `-MomentsUITesting` and
/// `-MomentsFriendDemo empty`: "Share with friends…" on the sample chapters.
/// The words are the library's, by the real rule (`FriendWordsOffer`); only
/// iCloud, the copies and the link are made up. Nothing is sent.
@MainActor
enum FriendStartDemo {
    enum State: String {
        /// Everything works.
        case plain
        /// Somebody else used this library, or it came from a backup.
        case asks, restored
        /// The library can't be read.
        case unread
        /// Preparing never ends.
        case slow
        /// The library changes at the first try.
        case changed
        /// iCloud is full, after the chapter was made.
        case full
        /// No answer to the setup, or to the photos.
        case unfinished, unknown
        /// One step holds only two photos.
        case rounds
        /// A video, and a text that iCloud hasn't yet.
        case leftOut
        /// The first photo can't be loaded.
        case missing
        /// Two starts that Moments was closed in: one empty, one not known.
        case interrupted
    }

    private static let video = "friend-start-demo-video"

    static let launchArgument = "-MomentsFriendStartDemo"

    static func startIfAsked(_ arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains("-MomentsUITesting"), let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count,
              let state = State(rawValue: arguments[index + 1]) else { return }
        FriendStarting.shared.madeUp = { (chapterID: String, container: ModelContainer) -> FriendStartTools in
            Made(state, chapterID: chapterID, container: container).tools
        }
        if state == .interrupted {
            FriendStarting.shared.madeUpInterrupted = [true, false].compactMap { (isEmpty: Bool) -> FriendInterruptedStart? in
                FriendChapterZone(zoneOwnerName: "_demo").map { FriendInterruptedStart(zone: $0, isEmpty: isEmpty, hasPhotos: !isEmpty) }
            }
        }
        if state == .leftOut { FriendStarting.shared.madeUpItems = [.init(id: video, isVideo: true)] }
    }

    @MainActor
    private final class Made {
        private let state: State
        private let chapterID: String
        private let container: ModelContainer
        private var answer: Bool?
        private var checks = 0

        init(_ state: State, chapterID: String, container: ModelContainer) {
            self.state = state
            self.chapterID = chapterID
            self.container = container
        }

        private var doubt: LibraryAccounts.Doubt? {
            guard answer == nil else { return nil }
            return state == .asks ? .otherAccount : state == .restored ? .backup : nil
        }

        private func offer(_ ids: [String]) async -> FriendChapterWords? {
            guard state != .unread else { return nil }
            let mayBring: Bool = doubt == nil && answer != false
            return await FriendWordsOffer(
                container: container, chapterID: chapterID, photoIDs: ids.filter { $0 != FriendStartDemo.video }, history: { mayBring ? .yes : .no },
                read: { (keys: Set<SyncRecordKey>) async -> FriendWordsRead? in
                    FriendBringDemo.read(keys, in: self.container, isWaiting: self.state == .leftOut)
                }
            ).make()
        }

        var tools: FriendStartTools {
            FriendStartTools(
                mustAsk: { self.doubt },
                keepAnswer: { (allMine: Bool) in self.answer = allMine },
                offer: { (ids: [String]) async -> FriendChapterWords? in await self.offer(ids) },
                isStill: { (_: FriendChapterWords) async -> Bool in
                    self.checks += 1
                    return self.state != .changed || self.checks > 1
                },
                prepare: { (ids: [String], progress: @escaping @MainActor (Int) -> Void) async throws -> [String: Int] in
                    progress(ids.count / 2)
                    if self.state == .slow { try await Task.sleep(for: .seconds(600)) }
                    // 60 photos of 17 MB each don't fit into one step.
                    let size: Int = self.state == .rounds ? 17_000_000 : 412_000
                    return Dictionary(uniqueKeysWithValues: ids.dropFirst(self.state == .missing ? 1 : 0).map { ($0, size) })
                },
                lend: { (_: [String], work: ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome in
                    try await work([])
                },
                newChapter: { MadeChapter(self.state) }
            )
        }
    }

    @MainActor
    private final class MadeChapter: FriendStartChapter {
        private let state: State
        private var looks = 0

        init(_ state: State) { self.state = state }

        private var empty: FriendWholeChapter {
            FriendWholeChapter(
                reading: FriendChapterReading(
                    records: [], zoneName: "moments-friends-v1-01234567-89AB-4CDE-8012-3456789ABCDE", me: "_demo", starter: "_demo"
                ),
                systemFields: [:]
            )
        }

        func create(name: String) async throws -> FriendSetupOutcome {
            state == .unfinished ? .unfinished(why: .wait(seconds: 1)) : .ready(empty)
        }

        func look() async -> FriendSetupOutcome { .unfinished(why: nil) }
        func remove() async -> FriendSetupOutcome { .notThere }
        func read() async throws -> FriendWholeChapter { empty }

        func send(
            _ step: FriendStep, seen: FriendWholeChapter, isStill: @escaping (FriendChapterWords) async -> Bool
        ) async throws -> FriendPostOutcome {
            switch state {
            case .full: .notThere(wasNever: true, why: .storageFull)
            case .unknown: .notKnown(mayStillAppear: true, why: .wait(seconds: 1))
            default: .added(notThereNow: [])
            }
        }

        /// The second look finds it.
        func finish() async -> FriendPostOutcome? {
            looks += 1
            return looks > 1 ? .added(notThereNow: []) : .notKnown(mayStillAppear: true, why: .wait(seconds: 1))
        }

        func link() async -> URL? { URL(string: "https://www.icloud.com/share/demo-start") }
    }
}
#endif
