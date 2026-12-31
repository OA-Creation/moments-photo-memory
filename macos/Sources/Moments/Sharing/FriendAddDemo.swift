#if DEBUG
// high-risk: sharing: made-up photos in place of the system's picker, for UI tests and screenshots
import Foundation
import MomentsCore

/// `-MomentsFriendAddDemo <state>`, together with `-MomentsFriendReadDemo`:
/// "Add photos…" takes these drawn pictures at once and opens no picker.
@MainActor
enum FriendAddDemo {
    enum State: String {
        /// Three, the last one without a date.
        case plain
        /// The third takes ten seconds.
        case slow
        /// One of three can't be loaded.
        case missing
        /// None can be loaded.
        case none
        /// More than one step holds.
        case many
    }

    static let launchArgument = "-MomentsFriendAddDemo"

    static var picks: [FriendAddPick]? {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        guard arguments.contains("-MomentsUITesting"), let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count,
              let state = State(rawValue: arguments[index + 1]) else { return nil }
        // Nov 29, 2026, 11:00, and a day later.
        let first: Double = 1_795_950_000
        return (0 ..< (state == .many ? 62 : 3)).map { (number: Int) -> FriendAddPick in
            let file: URL? = state == .none || state == .missing && number == 1 ? nil : FriendChaptersDemo.picture(number % 5 + 1)
            let time: ChapterPictureTime? = number == 2 ? nil : ChapterPictureTime(
                date: Date(timeIntervalSince1970: first + Double(number) * 86_400 / (state == .many ? 62 : 1)), isClockOnly: true
            )
            let waits: Bool = state == .slow && number == 2
            return FriendAddPick {
                if waits { try await Task.sleep(for: .seconds(10)) }
                guard let file else { throw CocoaError(.fileReadUnknown) }
                return ChapterPictureCopies.Loaded(content: .data(try Data(contentsOf: file)), takenAt: time)
            }
        }
    }
}
#endif
