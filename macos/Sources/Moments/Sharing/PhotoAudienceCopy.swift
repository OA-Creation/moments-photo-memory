// high-risk: privacy: the words that say whether the other person can see a photo
import Foundation
import MomentsCore

/// The words of the "who can see this" line. The page says nothing for the
/// states ``PhotoAudience`` leaves out.
enum PhotoAudienceCopy {
    static func line(_ audience: PhotoAudience, partner: String) -> String {
        switch audience {
        case .bothOfUs: String(localized: "You can both see this", table: "MainWindow")
        case .onlyMe: String(localized: "Only you can see this", table: "MainWindow")
        case .afterJoining: String(localized: "\(partner) can see this after joining", table: "MainWindow")
        case .wordsSealed: String(localized: "\(partner) sees the photo, your words stay sealed", table: "MainWindow")
        // Nobody is named before it is known whose account is whose.
        case .morePeople: String(localized: "Shared")
        }
    }

    static func whileWriting(_ audience: PhotoAudience, partner: String) -> String {
        switch audience {
        case .bothOfUs: String(localized: "Written here, you can both see it", table: "MainWindow")
        case .onlyMe: String(localized: "Written here, only you can see it", table: "MainWindow")
        case .afterJoining, .wordsSealed, .morePeople: line(audience, partner: partner)
        }
    }

    static func explanation(_ audience: PhotoAudience, partner: String, chapter: String) -> String? {
        switch audience {
        case .bothOfUs:
            String(localized: "This is in your shared chapter “\(chapter)”. \(partner) can see the photo, your words (earlier versions too) and the replies.", table: "MainWindow")
        case .onlyMe:
            String(localized: "This isn’t in a shared chapter. It syncs only between your own devices. If you move it to one later, \(partner) can see the photo and what you wrote.", table: "MainWindow")
        case .afterJoining:
            String(localized: "This is in your shared chapter “\(chapter)”. Once \(partner) accepts your invitation, they can see the photo and what you wrote.", table: "MainWindow")
        case .wordsSealed:
            String(localized: "\(partner) can see the photo and that you wrote something. The words open once \(partner) has written too.", table: "MainWindow")
        case .morePeople: nil // no words approved yet
        }
    }
}
