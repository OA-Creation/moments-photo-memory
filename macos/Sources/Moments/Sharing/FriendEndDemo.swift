#if DEBUG
// high-risk: sharing: ends a made-up chapter for UI tests and screenshots, never one in iCloud
import Foundation
import MomentsCore

/// How leaving the made-up chapter goes, or stopping the one that I started.
@MainActor
final class FriendEndDemo {
    enum State: String {
        /// Everything arrives at once.
        case whole
        /// The first way out gets no answer, and I am still in.
        case leaveLost
        /// I went in again, and my photos from before are there.
        case cameBack
        /// The chapter was stopped, but nobody hears so until "Check".
        case stopLost
    }

    static let launchArgument = "-MomentsFriendEndDemo"

    private let state: State
    private var wasAsked = false
    /// Out, or stopped.
    private(set) var isOver = false

    init(_ state: String?) { self.state = state.flatMap(State.init) ?? .whole }

    /// - Returns: false if the way out didn't arrive.
    func leave() -> Bool {
        if state == .leaveLost, !wasAsked {
            wasAsked = true
            return false
        }
        isOver = true
        return true
    }

    func stay(in zone: FriendChapterZone, journal: FriendJournal, cloud: FriendWritingDemo, words: any FriendContributing) -> FriendStayModel {
        if state == .cameBack { try? journal.begin(FriendAction(.enter, in: zone, person: "_me")) }
        return FriendStayModel(door: FriendDeparture(zone: zone, account: "_me", journal: journal, source: cloud, sink: cloud), words: words)
    }

    #if os(macOS)
    final class Stop: FriendStopDoor {
        private let demo: FriendEndDemo
        private let reader: FriendChapterReader<FriendWritingDemo>
        private(set) var isStopping = false

        init(_ demo: FriendEndDemo, _ reader: FriendChapterReader<FriendWritingDemo>) {
            self.demo = demo
            self.reader = reader
        }

        func read() async throws -> FriendWholeChapter { try await reader.read() }

        func stop() async throws -> FriendStopOutcome {
            isStopping = demo.state == .stopLost
            if isStopping { return .notKnown(why: .wait(seconds: 1)) }
            demo.isOver = true
            return .stopped
        }

        func lookAfterStop() async -> FriendStopOutcome? {
            isStopping = false
            demo.isOver = true
            return .stopped
        }

        func callOffStop() throws { isStopping = false }
    }
    #endif
}
#endif
